import Foundation
@testable import MediaMemoryCore
import XCTest

final class SegmentationPipelineTests: XCTestCase {
    func testSegmentationCannotAdvanceToSecondVideoWhileFirstIsRunning() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([3]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    scannedAsset(path: "/tmp/a.mp4", durationMS: 10_000, fingerprint: "a"),
                    scannedAsset(path: "/tmp/b.mp4", durationMS: 10_000, fingerprint: "b")
                ],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test")

        let first = try segmentationTarget(try await database.claimNextSegmentationJob())
        XCTAssertEqual(first.asset.relativePath, "a.mp4")
        let blocked = try await database.claimNextSegmentationJob()
        XCTAssertEqual(blocked, .idle)

        try await database.failSegmentationJob(claim: first.job.claimToken, message: "fixture")
        let second = try segmentationTarget(try await database.claimNextSegmentationJob())
        XCTAssertEqual(second.asset.relativePath, "b.mp4")
    }

    func testCommittedSuccessorsAreClaimableWithoutReconciliationAndKeepSourceUntilTerminal() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([4]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    scannedAsset(
                        path: "/tmp/reconciliation-window.mp4",
                        durationMS: 10_000,
                        fingerprint: "stable"
                    ),
                    scannedAsset(path: "/tmp/z-next.mp4", durationMS: 10_000, fingerprint: "next")
                ],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test")
        let segmentation = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: segmentation.job.claimToken,
            assetID: segmentation.asset.id,
            sourceFingerprint: segmentation.asset.fingerprint,
            algorithmVersion: "semantic-test",
            parametersJSON: "{\"algorithm_version\":\"semantic-test\"}",
            segments: [.init(startMS: 0, endMS: 10_000)]
        )

        let activeAfterSegmentation = try await database.hasActiveProcessingWork(
            assetID: segmentation.asset.id,
            requiresEvidence: true,
            requiresDescriptions: true
        )
        XCTAssertTrue(
            activeAfterSegmentation,
            "分片事务产生的证据任务仍持有当前视频"
        )

        let evidence = try indexTarget(try await database.claimNextIndexJob())
        try await commitIndex(database: database, target: evidence, text: "evidence")
        _ = try await database.activateReadySegmentation(assetID: segmentation.asset.id)
        let activeAfterEvidence = try await database.hasActiveProcessingWork(
            assetID: segmentation.asset.id,
            requiresEvidence: true,
            requiresDescriptions: true
        )
        XCTAssertTrue(
            activeAfterEvidence,
            "证据事务产生的描述任务仍持有当前视频"
        )

        let description = try indexTarget(try await database.claimNextDescribeJob())
        let next = try await database.nextSourceForPrefetch(after: description)
        XCTAssertEqual(next?.relativePath, "z-next.mp4")
        let stillBlocked = try await database.claimNextSegmentationJob()
        XCTAssertEqual(stillBlocked, .idle)
        try await database.failIndexJob(
            claim: description.job.claimToken,
            message: "terminal fixture"
        )
        let stale = try await database.nextSourceForPrefetch(after: description)
        XCTAssertNil(stale)
        let activeAfterTerminalFailure = try await database.hasActiveProcessingWork(
            assetID: segmentation.asset.id,
            requiresEvidence: true,
            requiresDescriptions: true
        )
        XCTAssertFalse(
            activeAfterTerminalFailure,
            "描述失败也是终态，不应永久保留整段源视频"
        )
    }

    func testFailedSuccessorInsertRollsBackEvidenceAndCanRetryTheSameClaim() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let url = temporary.url.appending(path: "handoff.sqlite")
        let database = try MediaDatabase(url: url)
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data())
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/tmp/handoff.mp4", durationMS: 10_000, fingerprint: "stable")],
                unstableFileCount: 0, skippedFileCount: 0, errors: []
            )
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test")
        let parent = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: parent.job.claimToken, assetID: parent.asset.id,
            sourceFingerprint: parent.asset.fingerprint, algorithmVersion: "semantic-test",
            parametersJSON: "{\"algorithm_version\":\"semantic-test\"}",
            segments: [.init(startMS: 0, endMS: 10_000)]
        )
        let evidence = try indexTarget(try await database.claimNextIndexJob())
        let fault = try SQLiteConnection(url: url)
        try fault.execute("""
            CREATE TRIGGER reject_successor BEFORE INSERT ON job
            WHEN NEW.kind = 'describe_segment'
            BEGIN SELECT RAISE(ABORT, 'injected enqueue failure'); END
            """)
        do {
            try await commitIndex(database: database, target: evidence, text: "retry")
            XCTFail("后继任务写入失败时，证据提交也必须失败")
        } catch let error as SQLiteFailure {
            XCTAssertTrue(error.localizedDescription.contains("injected enqueue failure"))
        }
        let revision = try await database.descriptionInputRevision(segmentID: evidence.segment.id)
        let progress = try await database.indexingProgress()
        XCTAssertNil(revision)
        XCTAssertEqual(progress.running, 1)

        try fault.execute("DROP TRIGGER reject_successor")
        try await commitIndex(database: database, target: evidence, text: "retry")
        let description = try indexTarget(try await database.claimNextDescribeJob())
        XCTAssertEqual(description.segment.id, evidence.segment.id)
    }

    func testPlannerConfigurationChangeCreatesANewSegmentationGeneration() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let source = temporary.url.appending(path: "planner-config.bin")
        try Data("planner-config".utf8).write(to: source)
        let snapshot = try FileFingerprint.snapshot(for: source)
        let fingerprint = try FileFingerprint.lightFingerprint(for: source, snapshot: snapshot)
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([5]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: source.path, durationMS: 20_000, fingerprint: fingerprint)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        let extractor: ContentSegmenter.FeatureExtractor = { _, _ in
            TimelineFeatureExtractionResult(durationMS: 20_000, candidates: [])
        }
        let sourceCache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )
        let first = ContentSegmenter(
            database: database,
            sourceCache: sourceCache,
            extractFeatures: extractor
        )
        let firstSummary = try await first.runUntilIdle()
        XCTAssertEqual(firstSummary.succeeded, 1)

        let changedPlanner = SemanticSegmentPlanner(
            configuration: .init(
                minimumDurationMS: 5_000,
                targetMinimumDurationMS: 9_000,
                targetMaximumDurationMS: 16_000,
                hardMaximumDurationMS: 30_000
            )
        )
        let changed = ContentSegmenter(
            database: database,
            sourceCache: sourceCache,
            planner: changedPlanner,
            extractFeatures: extractor
        )
        let progress = try await changed.prepareQueue()
        XCTAssertEqual(progress.pending, 1)
        XCTAssertEqual(progress.succeeded, 0)
    }

    func testNewAlgorithmCancelsOlderStagedGenerationAndCannotRollBackSearch() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([7]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/tmp/upgrade.mp4", durationMS: 40_000, fingerprint: "stable")],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        for ordinal in 0..<2 {
            let legacy = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(database: database, target: legacy, text: "legacy \(ordinal)")
        }
        let assets = try await database.mediaAssets()
        let asset = try XCTUnwrap(assets.first)

        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-v2")
        let v2Claim = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: v2Claim.job.claimToken,
            assetID: asset.id,
            sourceFingerprint: asset.fingerprint,
            algorithmVersion: "semantic-v2",
            parametersJSON: "{\"algorithm_version\":\"semantic-v2\"}",
            segments: [.init(startMS: 0, endMS: 20_000), .init(startMS: 20_000, endMS: 40_000)]
        )
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        let staleV2IndexClaim = try indexTarget(try await database.claimNextIndexJob())

        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-v3")
        let v3Claim = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: v3Claim.job.claimToken,
            assetID: asset.id,
            sourceFingerprint: asset.fingerprint,
            algorithmVersion: "semantic-v3",
            parametersJSON: "{\"algorithm_version\":\"semantic-v3\"}",
            segments: [
                .init(startMS: 0, endMS: 10_000),
                .init(startMS: 10_000, endMS: 25_000),
                .init(startMS: 25_000, endMS: 40_000)
            ]
        )

        do {
            try await commitIndex(database: database, target: staleV2IndexClaim, text: "stale v2")
            XCTFail("被新算法取代的旧代际认领不应再提交")
        } catch MediaDatabaseDerivationError.staleClaim {
            // expected
        }

        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        for ordinal in 0..<3 {
            let v3 = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(database: database, target: v3, text: "v3 \(ordinal)")
        }
        let activatedV3 = try await database.activateReadySegmentation(assetID: asset.id)
        XCTAssertTrue(activatedV3)
        let activeStarts = try await database.segments(assetID: asset.id).map(\.startMS)
        XCTAssertEqual(activeStarts, [0, 10_000, 25_000])
        let activatedAgain = try await database.activateReadySegmentation(assetID: asset.id)
        XCTAssertFalse(activatedAgain)
        let stillActiveStarts = try await database.segments(assetID: asset.id).map(\.startMS)
        XCTAssertEqual(stillActiveStarts, [0, 10_000, 25_000])

        let inspection = try SQLiteConnection(url: temporary.url.appending(path: "test.sqlite"))
        let retained = try inspection.prepare(
            """
            SELECT start_ms, segmentation_run_id
            FROM segment
            WHERE asset_id = ? AND is_active = 0
            ORDER BY ordinal
            """
        )
        try retained.bind(.text(asset.id), at: 1)
        var retainedStarts: [Int64] = []
        var retainedRunIDs: [String?] = []
        while try retained.step() {
            retainedStarts.append(retained.integer(at: 0))
            retainedRunIDs.append(retained.text(at: 1))
        }
        XCTAssertEqual(retainedStarts, [0, 20_000], "上一代必须是真正活动过的 V1，而非取消的 V2")
        XCTAssertTrue(retainedRunIDs.allSatisfy { $0 == nil })
    }

    func testRemovingAssetDeletesAssetLevelSegmentationJob() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([6]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/tmp/remove.mp4", durationMS: 10_000, fingerprint: "stable")],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        let assets = try await database.mediaAssets()
        let asset = try XCTUnwrap(assets.first)
        let queued = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test")
        XCTAssertEqual(queued.pending, 1)

        try await database.removeAsset(assetID: asset.id)
        let progress = try await database.segmentationProgress()
        XCTAssertEqual(progress.total, 0)
        let claim = try await database.claimNextSegmentationJob()
        XCTAssertEqual(claim, .idle)
    }

    func testSourceChangeRequeuesFailedSegmentationForNewFingerprint() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([8]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/tmp/source-change.mp4", durationMS: 10_000, fingerprint: "old")],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test")
        let stale = try segmentationTarget(try await database.claimNextSegmentationJob())

        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/tmp/source-change.mp4", durationMS: 11_000, fingerprint: "new")],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.failSegmentationJob(
            claim: stale.job.claimToken,
            message: "source changed"
        )
        let reconciled = try await database.reconcileSegmentationJobs(
            algorithmVersion: "semantic-test"
        )
        XCTAssertEqual(reconciled.pending, 1)
        XCTAssertEqual(reconciled.failed, 0)
        let refreshed = try segmentationTarget(try await database.claimNextSegmentationJob())
        XCTAssertEqual(refreshed.asset.fingerprint, "new")
        XCTAssertEqual(refreshed.asset.durationMS, 11_000)
    }

    func testFailedSegmentationStaysFailedUntilExplicitRetry() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let source = temporary.url.appending(path: "failure.bin")
        try Data("failure-fixture".utf8).write(to: source)
        let snapshot = try FileFingerprint.snapshot(for: source)
        let fingerprint = try FileFingerprint.lightFingerprint(for: source, snapshot: snapshot)
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([9]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: source.path, durationMS: 10_000, fingerprint: fingerprint)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        let sourceCache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )
        let segmenter = ContentSegmenter(database: database, sourceCache: sourceCache) { _, _ in
            throw SegmentationFixtureError.detectorFailed
        }

        let first = try await segmenter.runUntilIdle()
        let failedProgress = try await segmenter.progress()
        XCTAssertEqual(first, IndexRunSummary(succeeded: 0, failed: 1))
        XCTAssertEqual(failedProgress.failed, 1)

        let second = try await segmenter.runUntilIdle()
        let preservedProgress = try await segmenter.progress()
        XCTAssertEqual(second, IndexRunSummary(succeeded: 0, failed: 0))
        XCTAssertEqual(preservedProgress.failed, 1)
        XCTAssertEqual(preservedProgress.pending, 0)

        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        let blockedLegacy = try await database.indexingProgress()
        XCTAssertEqual(blockedLegacy.total, 0, "分片失败时也不能退回固定20秒模型链")
    }

    func testContentSegmentationBlocksLegacyIndexingAndCreatesVariableGeneration() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let source = temporary.url.appending(path: "clip.bin")
        try Data("read-only-media-fixture".utf8).write(to: source)
        let snapshot = try FileFingerprint.snapshot(for: source)
        let fingerprint = try FileFingerprint.lightFingerprint(for: source, snapshot: snapshot)
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([1]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    scannedAsset(
                        path: source.path,
                        durationMS: 45_000,
                        fingerprint: fingerprint
                    )
                ],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )

        let sourceCache = LocalSourceCache(
            workRoot: temporary.url,
            minimumFreeBytes: 0,
            availableCapacity: { _ in Int64.max }
        )
        let segmenter = ContentSegmenter(database: database, sourceCache: sourceCache) { _, _ in
            TimelineFeatureExtractionResult(
                durationMS: 45_000,
                candidates: [
                    .init(
                        timeMS: 9_000,
                        evidence: .visualChange(score: 0.9, previousSampleTimeMS: 8_500)
                    ),
                    .init(
                        timeMS: 21_000,
                        evidence: .silenceEnd(startTimeMS: 19_000, durationMS: 2_000)
                    ),
                    .init(
                        timeMS: 34_000,
                        evidence: .visualChange(score: 0.8, previousSampleTimeMS: 33_500)
                    )
                ]
            )
        }
        let queued = try await segmenter.prepareQueue()
        XCTAssertEqual(queued.pending, 1)
        let assetsBeforePlanning = try await database.mediaAssets()
        let assetBeforePlanning = try XCTUnwrap(assetsBeforePlanning.first)
        let fallbackBeforePlanning = try await database.segments(assetID: assetBeforePlanning.id)
        XCTAssertTrue(fallbackBeforePlanning.isEmpty, "没有旧索引的新视频不应保留固定20秒占位片段")

        // The scan-time V1 fallback must never start model work while semantic
        // segmentation for this asset is pending.
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        let blockedProgress = try await database.indexingProgress()
        XCTAssertEqual(blockedProgress.total, 0)

        let summary = try await segmenter.runUntilIdle()
        XCTAssertEqual(summary, IndexRunSummary(succeeded: 1, failed: 0))
        let assets = try await database.mediaAssets()
        let asset = try XCTUnwrap(assets.first)
        let semantic = try await database.segments(assetID: asset.id)
        XCTAssertEqual(semantic.map(\.startMS), [0, 9_000, 21_000, 34_000])
        XCTAssertEqual(semantic.map(\.endMS), [9_000, 21_000, 34_000, 45_000])
        XCTAssertTrue(semantic.allSatisfy { $0.segmentationVersion == 2 })
        let observations = try await database.activeTimelineBoundaryObservations(assetID: asset.id)
        XCTAssertEqual(observations.map(\.timeMS), [9_000, 21_000, 34_000])
        XCTAssertEqual(observations.map(\.kind), [.visualChange, .silenceEnd, .visualChange])

        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        let semanticProgress = try await database.indexingProgress()
        XCTAssertEqual(semanticProgress.pending, 4)
    }

    func testSearchKeepsOldGenerationUntilNewEmbeddingsAreCompleteThenSwitchesAtomically() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([2]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    scannedAsset(
                        path: "/tmp/legacy.mp4",
                        durationMS: 40_000,
                        fingerprint: "stable-fingerprint"
                    )
                ],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()

        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        for ordinal in 0..<2 {
            let target = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(
                database: database,
                target: target,
                text: ordinal == 0 ? "旧代际仍然可搜索" : "旧代际第二段"
            )
        }
        let assets = try await database.mediaAssets()
        let asset = try XCTUnwrap(assets.first)
        let legacyIDs = try await database.segments(assetID: asset.id).map(\.id)
        let initialMatches = try await database.literalSearch(query: "旧代际")
        XCTAssertEqual(initialMatches.count, 2)

        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test-v2")
        let segmentationTarget = try segmentationTarget(
            try await database.claimNextSegmentationJob()
        )
        try await database.commitSegmentation(
            claim: segmentationTarget.job.claimToken,
            assetID: asset.id,
            sourceFingerprint: asset.fingerprint,
            algorithmVersion: "semantic-test-v2",
            parametersJSON: "{\"algorithm_version\":\"semantic-test-v2\"}",
            segments: [
                .init(startMS: 0, endMS: 12_000),
                .init(startMS: 12_000, endMS: 27_000),
                .init(startMS: 27_000, endMS: 40_000)
            ]
        )
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )

        let stagedActiveIDs = try await database.segments(assetID: asset.id).map(\.id)
        let stagedMatches = try await database.literalSearch(query: "旧代际")
        XCTAssertEqual(stagedActiveIDs, legacyIDs)
        XCTAssertEqual(stagedMatches.count, 2)

        for ordinal in 0..<3 {
            let target = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(
                database: database,
                target: target,
                text: "新代际片段\(ordinal + 1)"
            )
            if ordinal < 2 {
                let activated = try await database.activateReadySegmentation(assetID: asset.id)
                let currentIDs = try await database.segments(assetID: asset.id).map(\.id)
                XCTAssertFalse(activated)
                XCTAssertEqual(currentIDs, legacyIDs)
            }
        }

        let activated = try await database.activateReadySegmentation(assetID: asset.id)
        XCTAssertTrue(activated)
        let active = try await database.segments(assetID: asset.id)
        XCTAssertEqual(active.map(\.startMS), [0, 12_000, 27_000])
        XCTAssertEqual(active.map(\.endMS), [12_000, 27_000, 40_000])
        let oldMatches = try await database.literalSearch(query: "旧代际")
        let newMatches = try await database.literalSearch(query: "新代际")
        let switchedProgress = try await database.indexingProgress()
        XCTAssertTrue(oldMatches.isEmpty)
        XCTAssertEqual(newMatches.count, 3)
        XCTAssertEqual(switchedProgress.succeeded, 3)
    }

    func testOldVisualDescriptionRemainsSearchableUntilActiveDescriptionsAreComplete() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([3]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/tmp/visual-fallback.mp4", durationMS: 40_000, fingerprint: "stable")],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        for ordinal in 0..<2 {
            let legacy = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(database: database, target: legacy, text: "legacy transcript \(ordinal)")
            if ordinal == 0 {
                try await saveDescription(
                    database: database,
                    segment: legacy.segment,
                    asset: legacy.asset,
                    summary: "violetumbrella"
                )
            }
        }
        let assets = try await database.mediaAssets()
        let asset = try XCTUnwrap(assets.first)

        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-v2")
        let segmentation = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: segmentation.job.claimToken,
            assetID: asset.id,
            sourceFingerprint: asset.fingerprint,
            algorithmVersion: "semantic-v2",
            parametersJSON: "{\"algorithm_version\":\"semantic-v2\"}",
            segments: [
                .init(startMS: 0, endMS: 12_000),
                .init(startMS: 12_000, endMS: 27_000),
                .init(startMS: 27_000, endMS: 40_000)
            ]
        )
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        for ordinal in 0..<3 {
            let current = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(database: database, target: current, text: "current transcript \(ordinal)")
        }
        let activated = try await database.activateReadySegmentation(assetID: asset.id)
        XCTAssertTrue(activated)

        let fallback = try await database.literalSearch(query: "violetumbrella")
        XCTAssertEqual(fallback.count, 1)
        XCTAssertEqual(fallback.first?.evidence.kind, .visual)
        let fallbackSegmentID = try XCTUnwrap(fallback.first?.segmentID)
        let fallbackContext = try await database.searchContext(segmentID: fallbackSegmentID)
        XCTAssertNotNil(fallbackContext)

        let activeSegments = try await database.segments(assetID: asset.id)
        for segment in activeSegments {
            try await saveDescription(
                database: database,
                segment: segment,
                asset: asset,
                summary: "current visual \(segment.ordinal)"
            )
        }
        let afterDescriptions = try await database.literalSearch(query: "violetumbrella")
        XCTAssertTrue(afterDescriptions.isEmpty)
    }

    func testActivationRetiresOldJobsAndModelChangesCannotBlockNextAsset() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let url = temporary.url.appending(path: "test.sqlite")
        let database = try MediaDatabase(url: url)
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([1]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    scannedAsset(path: "/synthetic/a.mp4", durationMS: 40_000, fingerprint: "a"),
                    scannedAsset(path: "/synthetic/b.mp4", durationMS: 10_000, fingerprint: "b")
                ],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "generation-2")
        let original = try segmentationTarget(try await database.claimNextSegmentationJob())
        let beforePlanning = try await database.segments(assetID: original.asset.id)
        XCTAssertTrue(beforePlanning.isEmpty, "新素材必须直接进入语义分片")
        try await database.commitSegmentation(
            claim: original.job.claimToken,
            assetID: original.asset.id,
            sourceFingerprint: original.asset.fingerprint,
            algorithmVersion: "generation-2",
            parametersJSON: "{\"algorithm_version\":\"generation-2\"}",
            segments: [.init(startMS: 0, endMS: 20_000), .init(startMS: 20_000, endMS: 40_000)]
        )
        try await database.reconcileIndexJobs(embeddingModelID: "embedding-model", inputVersion: "pipeline-v1")
        for _ in 0..<2 {
            try await commitIndex(database: database, target: indexTarget(try await database.claimNextIndexJob()), text: "original")
        }
        try await database.reconcileDescribeJobs()
        let oldRunning = try indexTarget(try await database.claimNextDescribeJob())
        let oldRevision = try XCTUnwrap(oldRunning.descriptionInputRevision)
        // Leave one description running and another pending at cutover.
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "generation-3")
        let replacement = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: replacement.job.claimToken,
            assetID: replacement.asset.id,
            sourceFingerprint: replacement.asset.fingerprint,
            algorithmVersion: "generation-3",
            parametersJSON: "{\"algorithm_version\":\"generation-3\"}",
            segments: [.init(startMS: 0, endMS: 40_000)]
        )
        try await database.reconcileIndexJobs(embeddingModelID: "embedding-model", inputVersion: "pipeline-v1")
        try await commitIndex(database: database, target: indexTarget(try await database.claimNextIndexJob()), text: "replacement")
        let activated = try await database.activateReadySegmentation(assetID: original.asset.id)
        XCTAssertTrue(activated)

        do {
            try await database.completeDescribeJob(claim: oldRunning.job.claimToken, expectedInputRevision: oldRevision)
            XCTFail("已退役代际的运行 claim 必须在切代事务中失效")
        } catch MediaDatabaseDerivationError.staleClaim {
            // Expected: the old execution cannot commit after cutover.
        }
        let inspection = try SQLiteConnection(url: url)
        let retired = try inspection.prepare(
            """
            SELECT count(*) FROM job j JOIN segment s ON s.id = j.segment_id
            WHERE s.is_active = 0 AND j.kind = 'describe_segment' AND j.status = 'cancelled'
            """
        )
        XCTAssertTrue(try retired.step())
        XCTAssertEqual(retired.integer(at: 0), 2)
        XCTAssertFalse(try retired.step())

        try await database.reconcileDescribeJobs()
        try await Self.commitDescription(database: database, target: indexTarget(try await database.claimNextDescribeJob()))

        // A recipe update must requeue only the live generation, even though
        // the retained rollback generation still contains old embeddings.
        try await database.reconcileIndexJobs(embeddingModelID: "embedding-v2", inputVersion: "pipeline-v2")
        let reindex = try indexTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(reindex.segment.segmentationVersion, 3)
        try await commitIndex(
            database: database,
            target: reindex,
            text: "updated model",
            embeddingModelID: "embedding-v2",
            inputVersion: "pipeline-v2"
        )
        try await database.reconcileDescribeJobs()
        try await Self.commitDescription(database: database, target: indexTarget(try await database.claimNextDescribeJob()))
        try await database.retryFailedJobs(kind: .indexSegment)
        try await database.retryFailedJobs(kind: .describeSegment)
        let obsoletePending = try inspection.prepare(
            """
            SELECT count(*) FROM job j JOIN segment s ON s.id = j.segment_id
            WHERE s.is_active = 0 AND j.status IN ('pending', 'running')
            """
        )
        XCTAssertTrue(try obsoletePending.step())
        XCTAssertEqual(obsoletePending.integer(at: 0), 0)
        XCTAssertFalse(try obsoletePending.step())
        let retained = try await database.hasActiveProcessingWork(
            assetID: original.asset.id,
            requiresEvidence: true,
            requiresDescriptions: true
        )
        XCTAssertFalse(retained, "已完成素材不能被回滚代际的不可认领任务占住缓存")
        let nextAsset = try segmentationTarget(try await database.claimNextSegmentationJob())
        XCTAssertEqual(nextAsset.asset.relativePath, "b.mp4", "后续素材必须能继续推进")
    }

    func testDescriptionServiceConsumesStagedEvidenceBeforeSearchActivation() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(path: temporary.url.path, bookmark: Data([1]))
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [scannedAsset(path: "/synthetic/a.mp4", durationMS: 20_000, fingerprint: "stable")],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "generation-2")
        let original = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: original.job.claimToken,
            assetID: original.asset.id,
            sourceFingerprint: original.asset.fingerprint,
            algorithmVersion: "generation-2",
            parametersJSON: "{\"algorithm_version\":\"generation-2\"}",
            segments: [.init(startMS: 0, endMS: 20_000)]
        )
        try await database.reconcileIndexJobs(embeddingModelID: "embedding-model", inputVersion: "pipeline-v1")
        try await commitIndex(database: database, target: indexTarget(try await database.claimNextIndexJob()), text: "original")
        try await database.reconcileDescribeJobs()
        try await Self.commitDescription(database: database, target: indexTarget(try await database.claimNextDescribeJob()))
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "generation-3")
        let replacement = try segmentationTarget(try await database.claimNextSegmentationJob())
        try await database.commitSegmentation(
            claim: replacement.job.claimToken,
            assetID: replacement.asset.id,
            sourceFingerprint: replacement.asset.fingerprint,
            algorithmVersion: "generation-3",
            parametersJSON: "{\"algorithm_version\":\"generation-3\"}",
            segments: [.init(startMS: 0, endMS: 10_000), .init(startMS: 10_000, endMS: 20_000)]
        )
        try await database.reconcileIndexJobs(embeddingModelID: "embedding-model", inputVersion: "pipeline-v1")
        try await commitIndex(database: database, target: indexTarget(try await database.claimNextIndexJob()), text: "staged")
        try await database.reconcileDescribeJobs()
        let staged = try indexTarget(try await database.claimNextDescribeJob())
        let searchContext = try await database.searchContext(segmentID: staged.segment.id)
        XCTAssertNil(searchContext, "暂存代际仍不能作为活动检索上下文")
        let descriptionContext = try await database.descriptionContext(segmentID: staged.segment.id)
        let context = try XCTUnwrap(descriptionContext)
        let frames = try await database.segmentFrames(segmentID: staged.segment.id)
        let endpoint = URL(string: "http://127.0.0.1:1/unreachable")!
        let configuration = ModelConfiguration(
            asr: .init(transport: .openAITranscription, endpointURL: endpoint, modelID: "asr"),
            aligner: .init(transport: .mediaMemoryAlignment, endpointURL: endpoint, modelID: "aligner"),
            embedding: .init(transport: .mediaMemoryEmbedding, endpointURL: endpoint, modelID: "embedding"),
            description: .init(transport: .openAIChatCompletion, endpointURL: endpoint, modelID: "description"),
            localWorker: nil
        )
        let inputVersion = DescriptionService.inputVersion(
            context: context,
            frames: frames,
            modelID: configuration.description.derivationID
        )
        // Save a matching cache after claim so the real service can exercise
        // input preparation and atomic completion without any media/model I/O.
        try await database.saveDescription(
            segmentID: staged.segment.id,
            sourceFingerprint: staged.asset.fingerprint,
            expectedInputRevision: try XCTUnwrap(staged.descriptionInputRevision),
            modelID: configuration.description.derivationID,
            runtimeVersion: "test",
            promptVersion: DescriptionService.promptVersion,
            inputVersion: inputVersion,
            description: .init(summary: "staged cached description", visibleDetails: [], uncertainty: [])
        )
        let runtime = try LocalModelRuntime(configuration: configuration, apiKey: "", workRoot: temporary.url)
        let cache = LocalSourceCache(workRoot: temporary.url) { _ in
            throw SegmentationFixtureError.unexpectedSourceRead
        }
        let service = DescriptionService(
            database: database,
            configuration: configuration,
            runtime: runtime,
            sourceCache: cache,
            workRoot: temporary.url
        )
        let saved = try await service.description(for: staged)
        XCTAssertEqual(saved.description.summary, "staged cached description")
        let nextDescription = try await database.claimNextDescribeJob()
        XCTAssertEqual(nextDescription, .idle, "完成的暂存描述不能因 missingSegment 原地重试")
        let activated = try await database.activateReadySegmentation(assetID: original.asset.id)
        XCTAssertFalse(activated, "还有一段未建库，搜索切代仍应等待")
    }

    private func prepareDescriptions(
        _ database: MediaDatabase, count: Int
    ) async throws -> AssetSegmentationTarget {
        let job = try segmentationTarget(try await database.claimNextSegmentationJob())
        let size = Int64(10_000 / count)
        try await database.commitSegmentation(
            claim: job.job.claimToken, assetID: job.asset.id,
            sourceFingerprint: job.asset.fingerprint, algorithmVersion: "semantic-test",
            parametersJSON: "{\"algorithm_version\":\"semantic-test\"}",
            segments: (0..<count).map { .init(startMS: Int64($0) * size, endMS: Int64($0 + 1) * size) }
        )
        for _ in 0..<count {
            let target = try indexTarget(try await database.claimNextIndexJob())
            try await commitIndex(database: database, target: target, text: "evidence")
        }
        _ = try await database.activateReadySegmentation(assetID: job.asset.id)
        return job
    }

    private func queueFixture(_ directory: URL, files: [String]) async throws -> MediaDatabase {
        let database = try MediaDatabase(url: directory.appending(path: "queue.sqlite"))
        let root = try await database.addLibraryRoot(path: directory.path, bookmark: Data([1]))
        let assets = try files.map { name in
            let url = directory.appending(path: name)
            try Data(repeating: 7, count: 1_024).write(to: url)
            let snapshot = try FileFingerprint.snapshot(for: url)
            return scannedAsset(
                path: url.path, durationMS: 10_000,
                fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot)
            )
        }
        try await database.applyScan(
            rootID: root.id,
            result: .init(assets: assets, unstableFileCount: 0, skippedFileCount: 0, errors: [])
        )
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "semantic-test")
        return database
    }

    func testSerialDescriptionReleasesSourceButHoldsBackNextModelUntilCancellation() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try await queueFixture(temporary.url, files: ["a.mp4", "b.mp4"])
        let cache = LocalSourceCache(workRoot: temporary.url, minimumFreeBytes: 0, availableCapacity: { _ in 100_000_000 })
        let first = try await prepareDescriptions(database, count: 1)
        let probe = DescriptionProbe()
        let queue = DescriptionQueue(
            database: database, sourceCache: cache, concurrency: 1,
            canAdvance: { (try? await database.nextSourceForPrefetch(after: $0)) != nil }
        ) { target, ready in
            _ = try await cache.localURL(for: target.asset)
            try await ready?()
            try await probe.wait()
        }
        let drain = Task { try await queue.runPreparedQueue(onEvent: { _ in }) }
        defer { drain.cancel() }
        try await probe.waitForCount(1)
        let held = await cache.cachedAssetID()
        XCTAssertNil(held)
        let second = try await prepareDescriptions(database, count: 1)
        XCTAssertNotEqual(second.asset.id, first.asset.id)
        _ = try await cache.localURL(for: second.asset)
        await queue.notifyNewEvidence()
        let gate = cache.serialDescription
        let acquired = await gate.acquireIfIdle()
        XCTAssertFalse(acquired)
        let active = try await database.describeProgress()
        XCTAssertEqual(active.running, 1)
        drain.cancel()
        do { _ = try await drain.value; XCTFail("Expected cancellation") } catch is CancellationError {}
        let released = await gate.acquireIfIdle()
        XCTAssertTrue(released)
        if released { await gate.release() }
        let final = try await database.describeProgress()
        XCTAssertEqual(final.pending, 2)
        XCTAssertEqual(final.running, 0)
        XCTAssertEqual(final.failed, 0)
    }

    func testParallelDescriptionsCanAdvanceSourceAndWakeBeforeFirstResponse() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try await queueFixture(temporary.url, files: ["a.mp4", "b.mp4"])
        let cache = LocalSourceCache(workRoot: temporary.url, minimumFreeBytes: 0, availableCapacity: { _ in 1_000_000 })
        let first = try await prepareDescriptions(database, count: 1)
        let probe = DescriptionProbe()
        let queue = DescriptionQueue(database: database, sourceCache: cache, concurrency: 2) { target, ready in
            _ = try await cache.localURL(for: target.asset)
            try await ready?()
            try await probe.wait()
            try await Self.commitDescription(database: database, target: target)
        }
        let drain = Task { try await queue.runPreparedQueue() }
        defer { drain.cancel() }
        try await probe.waitForCount(1)
        let hasWork = try await database.hasActiveProcessingWork(
            assetID: first.asset.id, requiresEvidence: true, requiresDescriptions: true
        )
        let held = await cache.cachedAssetID()
        XCTAssertTrue(hasWork)
        XCTAssertNil(held)
        let second = try await prepareDescriptions(database, count: 1)
        XCTAssertNotEqual(second.asset.id, first.asset.id)
        await queue.notifyNewEvidence()
        try await probe.waitForCount(2)
        let running = try await database.describeProgress()
        XCTAssertEqual(running.running, 2)
        await probe.unblock()
        let result = try await drain.value
        XCTAssertEqual(result, .init(succeeded: 2, failed: 0))
    }

    func testDescriptionLimitCancellationAndIsolatedFailure() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try await queueFixture(temporary.url, files: ["a.mp4"])
        let cache = LocalSourceCache(workRoot: temporary.url, minimumFreeBytes: 0, availableCapacity: { _ in 1_000_000 })
        let asset = try await prepareDescriptions(database, count: 5).asset
        let probe = DescriptionProbe()
        let queue = DescriptionQueue(database: database, sourceCache: cache, concurrency: 2) { target, ready in
            _ = try await cache.localURL(for: target.asset)
            try await ready?()
            try await probe.wait()
            if target.segment.ordinal == 1 { throw CocoaError(.formatting) }
            try await Self.commitDescription(database: database, target: target)
        }
        let drain = Task { try await queue.runPreparedQueue() }
        defer { drain.cancel() }
        try await probe.waitForCount(2)
        let inflight = try await database.describeProgress()
        XCTAssertEqual(inflight.running, 2)
        XCTAssertEqual(inflight.pending, 3)
        let held = await cache.cachedAssetID()
        XCTAssertEqual(held, asset.id)
        drain.cancel()
        do {
            _ = try await drain.value
            XCTFail("Expected cancelled drain")
        } catch is CancellationError {}
        let pending = try await database.describeProgress()
        XCTAssertEqual(pending.running, 0)
        XCTAssertEqual(pending.pending, 5)
        XCTAssertEqual(pending.failed, 0)
        await probe.unblock()
        let result = try await queue.runPreparedQueue()
        XCTAssertEqual(result, .init(succeeded: 4, failed: 1))
        let serial = DescriptionQueue(database: database, sourceCache: cache, concurrency: 1) { target, ready in
            XCTAssertNil(ready)
            try await Self.commitDescription(database: database, target: target)
        }
        _ = try await serial.retryFailed()
        let retry = try await serial.runPreparedQueue()
        XCTAssertEqual(retry, .init(succeeded: 1, failed: 0))
    }

    func testChangingDescriptionLimitWhileRunningDoesNotCancelClaims() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try await queueFixture(temporary.url, files: ["a.mp4"])
        _ = try await prepareDescriptions(database, count: 5)
        let probe = DescriptionProbe()
        let queue = DescriptionQueue(
            database: database, sourceCache: .init(workRoot: temporary.url), concurrency: 1
        ) { target, ready in
            try await ready?()
            try await probe.wait()
            try await Self.commitDescription(database: database, target: target)
        }
        let drain = Task { try await queue.runPreparedQueue() }
        defer { drain.cancel() }
        try await probe.waitForCount(1)
        await queue.setConcurrency(4)
        try await probe.waitForCount(4)
        await queue.setConcurrency(1)
        let stillRunning = try await database.describeProgress()
        XCTAssertEqual(stillRunning.running, 4)
        XCTAssertEqual(stillRunning.pending, 1)
        await probe.unblock()
        let result = try await drain.value
        XCTAssertEqual(result, .init(succeeded: 5, failed: 0))
    }

    func testOfflineSourceParksParallelDescriptionsAndReturnsAllClaims() async throws {
        let temporary = try SegmentationTemporaryDirectory()
        let database = try await queueFixture(temporary.url, files: ["a.mp4"])
        _ = try await prepareDescriptions(database, count: 5)
        let queue = DescriptionQueue(
            database: database, sourceCache: .init(workRoot: temporary.url), concurrency: 2
        ) { target, _ in
            throw SourceUnavailableError(rootID: target.asset.rootID, underlying: CocoaError(.fileNoSuchFile))
        }
        let result = try await queue.runPreparedQueue()
        XCTAssertEqual(result, .init(succeeded: 0, failed: 0))
        let progress = try await database.describeProgress()
        XCTAssertEqual(progress.pending, 5)
        XCTAssertEqual(progress.running, 0)
        XCTAssertEqual(progress.failed, 0)
    }

    private actor DescriptionProbe {
        private var count = 0
        private var blocked = true
        func wait() async throws {
            count += 1
            while blocked { try await Task.sleep(for: .milliseconds(5)) }
        }
        func unblock() { blocked = false }
        func waitForCount(_ n: Int) async throws {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while count < n {
                guard ContinuousClock.now < deadline else { throw CocoaError(.coderValueNotFound) }
                try await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    private func scannedAsset(
        path: String,
        durationMS: Int64,
        fingerprint: String
    ) -> ScannedMediaAsset {
        ScannedMediaAsset(
            relativePath: (path as NSString).lastPathComponent,
            standardizedPath: path,
            fileIdentifier: "segmentation-\((path as NSString).lastPathComponent)",
            fileSize: 1_024,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
            durationMS: durationMS,
            videoTrackCount: 1,
            audioTrackCount: 1,
            isPlayable: true,
            fingerprint: fingerprint,
            status: .ready,
            errorMessage: nil
        )
    }

    private func segmentationTarget(
        _ claim: AssetSegmentationClaim
    ) throws -> AssetSegmentationTarget {
        switch claim {
        case .target(let target):
            return target
        case .idle:
            return try XCTUnwrap(nil, "预期可认领分片任务")
        }
    }

    private func indexTarget(_ claim: JobClaim) throws -> SegmentIndexTarget {
        switch claim {
        case .target(let target):
            return target
        case .idle:
            return try XCTUnwrap(nil, "预期可认领建库任务")
        }
    }

    private func commitIndex(
        database: MediaDatabase,
        target: SegmentIndexTarget,
        text: String,
        embeddingModelID: String = "embedding-model",
        inputVersion: String = "pipeline-v1"
    ) async throws {
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: target.asset.fingerprint,
                transcripts: [
                    .init(
                        text: text,
                        language: "Chinese",
                        startMS: target.segment.startMS,
                        endMS: min(target.segment.endMS, target.segment.startMS + 1_000),
                        timingSource: "forced_alignment_sentence"
                    )
                ],
                ocr: [],
                frames: [
                    .init(
                        timeMS: target.segment.startMS,
                        relativePath: "Frames/segmentation/\(target.segment.ordinal).jpg",
                        perceptualHash: UInt64(target.segment.ordinal + 1)
                    )
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: embeddingModelID,
                runtimeVersion: "test"
            ),
            inputVersion: inputVersion
        )
    }

    private static func commitDescription(database: MediaDatabase, target: SegmentIndexTarget) async throws {
        try await database.commitDescription(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            sourceFingerprint: target.asset.fingerprint,
            expectedInputRevision: try XCTUnwrap(target.descriptionInputRevision),
            modelID: "description-model",
            runtimeVersion: "test",
            promptVersion: "prompt-v1",
            inputVersion: "description-v1",
            description: .init(summary: "fixture description", visibleDetails: [], uncertainty: [])
        )
    }

    private func saveDescription(
        database: MediaDatabase,
        segment: SegmentRecord,
        asset: MediaAssetRecord,
        summary: String
    ) async throws {
        let revisionValue = try await database.descriptionInputRevision(segmentID: segment.id)
        let revision = try XCTUnwrap(revisionValue)
        try await database.saveDescription(
            segmentID: segment.id,
            sourceFingerprint: asset.fingerprint,
            expectedInputRevision: revision,
            modelID: "description-model",
            runtimeVersion: "test",
            promptVersion: "prompt-v1",
            inputVersion: "description-v1",
            description: SegmentDescription(
                summary: summary,
                visibleDetails: [],
                uncertainty: []
            )
        )
    }
}

private enum SegmentationFixtureError: Error {
    case detectorFailed
    case unexpectedSourceRead
}

private final class SegmentationTemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "segmentation-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
