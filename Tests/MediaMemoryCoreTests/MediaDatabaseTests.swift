import Foundation
@testable import MediaMemoryCore
import XCTest

final class MediaDatabaseTests: XCTestCase {
    func testReadOnlyConnectionSeesWriterCommitsAndRejectsMutation() async throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "test.sqlite")
        let writer = try MediaDatabase(url: url)
        _ = try await writer.addLibraryRoot(
            path: temporary.url.appending(path: "one").path,
            bookmark: Data([1])
        )
        let reader = try MediaDatabase(readOnlyURL: url)
        let initialRoots = try await reader.libraryRoots()
        XCTAssertEqual(initialRoots.count, 1)
        let initialVersion = try await reader.dataVersion()

        _ = try await writer.addLibraryRoot(
            path: temporary.url.appending(path: "two").path,
            bookmark: Data([2])
        )
        let updatedSnapshot = try await reader.librarySnapshot()
        let updatedVersion = try await reader.dataVersion()
        XCTAssertEqual(updatedSnapshot.roots.count, 2)
        XCTAssertNotEqual(updatedVersion, initialVersion)

        do {
            _ = try await reader.addLibraryRoot(
                path: temporary.url.appending(path: "forbidden").path,
                bookmark: Data([3])
            )
            XCTFail("只读连接不应允许写入")
        } catch is SQLiteFailure {
            // Expected: SQLite enforces the App/search read boundary.
        }
    }

    func testRefusesToDowngradeANewerDatabase() throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "future.sqlite")
        do {
            let connection = try SQLiteConnection(url: url)
            try connection.execute("PRAGMA user_version = 99")
        }
        XCTAssertThrowsError(try MediaDatabase(url: url)) { error in
            XCTAssertEqual(
                error as? MediaDatabaseOpenError,
                .unsupportedSchemaVersion(99)
            )
        }
    }

    func testVersionSixMigrationBackfillsExistingVisualDescriptions() async throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "legacy-v5.sqlite")
        var database: MediaDatabase? = try MediaDatabase(url: url)
        let root = try await database!.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([6])
        )
        try await database!.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "legacy.mp4", durationMS: 10_000)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database!.seedLegacySegmentsForTesting()
        try await database!.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        let target = try unwrapTarget(try await database!.claimNextIndexJob())
        try await database!.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: testIndexOutput(
                fingerprint: target.asset.fingerprint,
                framePath: "Frames/legacy/00.jpg"
            ),
            inputVersion: "pipeline-v1"
        )
        let revisionValue = try await database!.descriptionInputRevision(segmentID: target.segment.id)
        let revision = try XCTUnwrap(revisionValue)
        try await database!.saveDescription(
            segmentID: target.segment.id,
            sourceFingerprint: target.asset.fingerprint,
            expectedInputRevision: revision,
            modelID: "description-model",
            runtimeVersion: "test",
            promptVersion: "prompt-v1",
            inputVersion: "input-v1",
            description: SegmentDescription(
                summary: "画面里有一座绿色拱门。",
                visibleDetails: [],
                uncertainty: []
            )
        )
        database = nil

        do {
            let legacy = try SQLiteConnection(url: url)
            try legacy.execute("DELETE FROM evidence_fts WHERE evidence_type = 'visual'")
            try legacy.execute("PRAGMA user_version = 5")
        }

        let migrated = try MediaDatabase(url: url)
        let matches = try await migrated.literalSearch(query: "绿色拱门")
        XCTAssertEqual(matches.first?.segmentID, target.segment.id)
        XCTAssertEqual(matches.first?.evidence.kind, .visual)
    }

    func testLegacyModelIdentityMigrationRelabelsCompletedDataWithoutModelWork() async throws {
        let temporary = try TemporaryDirectory()
        let databaseURL = temporary.url.appending(path: "identity.sqlite")
        let database = try MediaDatabase(url: databaseURL)
        let configuration = migrationConfiguration(root: temporary.url)
        let legacyIndexVersion = SegmentIndexer.legacyInputVersion(for: configuration)
        let currentIndexVersion = SegmentIndexer.inputVersion(for: configuration)
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([8])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "legacy.mp4", durationMS: 10_000)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        try await database.reconcileIndexJobs(
            embeddingModelID: configuration.embedding.modelID,
            inputVersion: legacyIndexVersion
        )
        let evidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: evidence.job.claimToken,
            segmentID: evidence.segment.id,
            output: testIndexOutput(
                fingerprint: evidence.asset.fingerprint,
                framePath: "Frames/legacy/00.jpg"
            ),
            inputVersion: legacyIndexVersion
        )

        try await database.reconcileDescribeJobs()
        let description = try unwrapTarget(try await database.claimNextDescribeJob())
        let legacyContextValue = try await database.searchContext(segmentID: evidence.segment.id)
        let legacyContext = try XCTUnwrap(legacyContextValue)
        let legacyFrames = try await database.segmentFrames(segmentID: evidence.segment.id)
        let legacyDescriptionVersion = DescriptionService.inputVersion(
            context: legacyContext,
            frames: legacyFrames,
            modelID: configuration.description.modelID
        )
        try await commitTestDescription(
            database: database,
            target: description,
            inputVersion: legacyDescriptionVersion,
            summary: "保留的旧描述",
            modelID: configuration.description.modelID,
            promptVersion: DescriptionService.promptVersion
        )

        // Reproduce the transitional build: it sees the new identity and turns
        // an otherwise complete evidence job back into work.
        try await database.reconcileIndexJobs(
            embeddingModelID: configuration.embedding.derivationID,
            inputVersion: currentIndexVersion
        )
        _ = try unwrapTarget(try await database.claimNextIndexJob())
        var progress = try await database.indexingProgress()
        XCTAssertEqual(progress.running, 1)

        let didMigrate = try await database.migrateLegacyModelIdentities(
            configuration: configuration,
            allowLegacyAdoption: true
        )
        let didMigrateAgain = try await database.migrateLegacyModelIdentities(
            configuration: configuration,
            allowLegacyAdoption: true
        )
        XCTAssertTrue(didMigrate)
        XCTAssertFalse(didMigrateAgain)

        progress = try await database.indexingProgress()
        XCTAssertEqual(progress.succeeded, 1)
        XCTAssertEqual(progress.pending, 0)
        XCTAssertEqual(progress.running, 0)
        let embeddings = try await database.storedEmbeddings(
            modelID: configuration.embedding.derivationID,
            inputVersion: currentIndexVersion
        )
        XCTAssertEqual(
            embeddings,
            [StoredEmbedding(segmentID: evidence.segment.id, values: [0.6, 0.8])]
        )

        let currentContextValue = try await database.searchContext(segmentID: evidence.segment.id)
        let currentContext = try XCTUnwrap(currentContextValue)
        let currentFrames = try await database.segmentFrames(segmentID: evidence.segment.id)
        let currentDescriptionVersion = DescriptionService.inputVersion(
            context: currentContext,
            frames: currentFrames,
            modelID: configuration.description.derivationID
        )
        let cached = try await database.cachedDescription(
            segmentID: evidence.segment.id,
            inputVersion: currentDescriptionVersion
        )
        XCTAssertEqual(cached?.description.summary, "保留的旧描述")
        XCTAssertEqual(cached?.modelID, configuration.description.derivationID)

        try await database.reconcileIndexJobs(
            embeddingModelID: configuration.embedding.derivationID,
            inputVersion: currentIndexVersion
        )
        try await database.reconcileDescribeJobs()
        let finalIndexProgress = try await database.indexingProgress()
        let finalDescriptionProgress = try await database.describeProgress()
        XCTAssertEqual(finalIndexProgress.pending, 0)
        XCTAssertEqual(finalDescriptionProgress.pending, 0)

        // The fixture is silent, so neither run is referenced by a transcript.
        // Their commit cohort must still migrate as complete provenance.
        let inspection = try SQLiteConnection(url: databaseURL, readOnly: true)
        let legacyRuns = try inspection.prepare(
            """
            SELECT count(*) FROM derivation_run
            WHERE (kind = 'asr' AND model_id = ?)
               OR (kind = 'alignment' AND model_id = ?)
            """
        )
        try legacyRuns.bind(.text(configuration.asr.modelID), at: 1)
        try legacyRuns.bind(.text(configuration.aligner.modelID), at: 2)
        XCTAssertTrue(try legacyRuns.step())
        XCTAssertEqual(legacyRuns.integer(at: 0), 0)
    }

    func testLegacyModelIdentityMigrationDoesNotAdoptDifferentPipeline() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "identity.sqlite"))
        let original = migrationConfiguration(root: temporary.url)
        let changed = migrationConfiguration(root: temporary.url, asrModelID: "new-asr-model")
        let legacyIndexVersion = SegmentIndexer.legacyInputVersion(for: original)
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([9])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "changed.mp4", durationMS: 10_000)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        try await database.reconcileIndexJobs(
            embeddingModelID: original.embedding.modelID,
            inputVersion: legacyIndexVersion
        )
        let evidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: evidence.job.claimToken,
            segmentID: evidence.segment.id,
            output: testIndexOutput(
                fingerprint: evidence.asset.fingerprint,
                framePath: "Frames/changed/00.jpg"
            ),
            inputVersion: legacyIndexVersion
        )

        let didMigrate = try await database.migrateLegacyModelIdentities(
            configuration: changed,
            allowLegacyAdoption: true
        )
        XCTAssertTrue(didMigrate)
        try await database.reconcileIndexJobs(
            embeddingModelID: changed.embedding.derivationID,
            inputVersion: SegmentIndexer.inputVersion(for: changed)
        )
        let progress = try await database.indexingProgress()
        XCTAssertEqual(progress.pending, 1)
        let incompatible = try await database.storedEmbeddings(
            modelID: changed.embedding.derivationID,
            inputVersion: SegmentIndexer.inputVersion(for: changed)
        )
        XCTAssertTrue(incompatible.isEmpty)
        let retainedLegacy = try await database.storedEmbeddings(
            modelID: original.embedding.modelID,
            inputVersion: legacyIndexVersion
        )
        XCTAssertEqual(retainedLegacy.count, 1)
    }

    func testLegacyModelIdentityMigrationDoesNotGuessSameNameSchemaTwoEndpoint() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "identity.sqlite"))
        let original = migrationConfiguration(root: temporary.url)
        let unproven = endpointMigrationConfiguration()
        let legacyIndexVersion = SegmentIndexer.legacyInputVersion(for: original)
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([10])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "same-name.mp4", durationMS: 10_000)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        try await database.reconcileIndexJobs(
            embeddingModelID: original.embedding.modelID,
            inputVersion: legacyIndexVersion
        )
        let evidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: evidence.job.claimToken,
            segmentID: evidence.segment.id,
            output: testIndexOutput(
                fingerprint: evidence.asset.fingerprint,
                framePath: "Frames/same-name/00.jpg"
            ),
            inputVersion: legacyIndexVersion
        )

        let didMigrate = try await database.migrateLegacyModelIdentities(
            configuration: unproven,
            allowLegacyAdoption: false
        )
        XCTAssertTrue(didMigrate)
        try await database.reconcileIndexJobs(
            embeddingModelID: unproven.embedding.derivationID,
            inputVersion: SegmentIndexer.inputVersion(for: unproven)
        )
        let progress = try await database.indexingProgress()
        XCTAssertEqual(progress.pending, 1)
        let incorrectlyAdopted = try await database.storedEmbeddings(
            modelID: unproven.embedding.derivationID,
            inputVersion: SegmentIndexer.inputVersion(for: unproven)
        )
        XCTAssertTrue(incorrectlyAdopted.isEmpty)
    }

    func testLegacyDescriptionIsNotRelabelledAfterEvidenceActuallyChanged() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "identity.sqlite"))
        let configuration = migrationConfiguration(root: temporary.url)
        let legacyIndexVersion = SegmentIndexer.legacyInputVersion(for: configuration)
        let currentIndexVersion = SegmentIndexer.inputVersion(for: configuration)
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([11])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "partial.mp4", durationMS: 10_000)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        try await database.reconcileIndexJobs(
            embeddingModelID: configuration.embedding.modelID,
            inputVersion: legacyIndexVersion
        )
        let legacyEvidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: legacyEvidence.job.claimToken,
            segmentID: legacyEvidence.segment.id,
            output: testIndexOutput(
                fingerprint: legacyEvidence.asset.fingerprint,
                framePath: "Frames/partial/old.jpg",
                frameHash: 1
            ),
            inputVersion: legacyIndexVersion
        )
        try await database.reconcileDescribeJobs()
        let legacyDescription = try unwrapTarget(try await database.claimNextDescribeJob())
        let oldContextValue = try await database.searchContext(segmentID: legacyEvidence.segment.id)
        let oldContext = try XCTUnwrap(oldContextValue)
        let oldFrames = try await database.segmentFrames(segmentID: legacyEvidence.segment.id)
        let oldDescriptionVersion = DescriptionService.inputVersion(
            context: oldContext,
            frames: oldFrames,
            modelID: configuration.description.modelID
        )
        try await commitTestDescription(
            database: database,
            target: legacyDescription,
            inputVersion: oldDescriptionVersion,
            summary: "只看过旧证据",
            modelID: configuration.description.modelID,
            promptVersion: DescriptionService.promptVersion
        )

        // The transitional build commits a genuinely different frame before
        // the fixed build can migrate the remaining legacy rows.
        try await database.requeueSegmentIndexJob(segmentID: legacyEvidence.segment.id)
        let refreshedEvidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: refreshedEvidence.job.claimToken,
            segmentID: refreshedEvidence.segment.id,
            output: testIndexOutput(
                fingerprint: refreshedEvidence.asset.fingerprint,
                framePath: "Frames/partial/new.jpg",
                frameHash: 2,
                asrModelID: configuration.asr.derivationID,
                alignerModelID: configuration.aligner.derivationID,
                embeddingModelID: configuration.embedding.derivationID
            ),
            inputVersion: currentIndexVersion
        )

        _ = try await database.migrateLegacyModelIdentities(
            configuration: configuration,
            allowLegacyAdoption: true
        )
        try await database.reconcileDescribeJobs()

        let latest = try await database.latestDescription(segmentID: legacyEvidence.segment.id)
        XCTAssertEqual(latest?.description.summary, "只看过旧证据")
        XCTAssertEqual(latest?.modelID, configuration.description.modelID)
        let descriptionProgress = try await database.describeProgress()
        XCTAssertEqual(descriptionProgress.pending, 1)
        let newContextValue = try await database.searchContext(segmentID: legacyEvidence.segment.id)
        let newContext = try XCTUnwrap(newContextValue)
        let newFrames = try await database.segmentFrames(segmentID: legacyEvidence.segment.id)
        let currentDescriptionVersion = DescriptionService.inputVersion(
            context: newContext,
            frames: newFrames,
            modelID: configuration.description.derivationID
        )
        let incorrectlyAdopted = try await database.cachedDescription(
            segmentID: legacyEvidence.segment.id,
            inputVersion: currentDescriptionVersion
        )
        XCTAssertNil(incorrectlyAdopted)
    }

    func testScanCreatesStableAssetWithoutNewFallbackAndPreservesExistingLegacySegments() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([1, 2, 3])
        )
        let first = sampleAsset(relativePath: "clip.mp4", durationMS: 45_001)

        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [first],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )

        let assets = try await database.mediaAssets(rootID: root.id)
        XCTAssertEqual(assets.count, 1)
        let beforeSegmentation = try await database.segments(assetID: try XCTUnwrap(assets.first?.id))
        XCTAssertTrue(beforeSegmentation.isEmpty, "新素材等待语义分片，不生成随即删除的 V1 占位段")

        // An existing library can still contain the historical generation.
        try await database.seedLegacySegmentsForTesting()
        let segments = try await database.segments(assetID: try XCTUnwrap(assets.first?.id))
        XCTAssertEqual(segments.map(\.startMS), [0, 20_000, 40_000])
        XCTAssertEqual(segments.map(\.endMS), [20_000, 40_000, 45_001])

        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [first],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        let rescanned = try await database.mediaAssets(rootID: root.id)
        let stableSegments = try await database.segments(assetID: try XCTUnwrap(rescanned.first?.id))
        XCTAssertEqual(stableSegments.map(\.id), segments.map(\.id))
    }

    func testMoveKeepsAssetIdentityWhenFileIdentifierIsStable() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([4, 5, 6])
        )
        let original = sampleAsset(relativePath: "before.mp4", durationMS: 10_000)
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [original], unstableFileCount: 0, skippedFileCount: 0, errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        let originalAssets = try await database.mediaAssets(rootID: root.id)
        let originalID = try XCTUnwrap(originalAssets.first?.id)

        let moved = sampleAsset(relativePath: "folder/after.mp4", durationMS: 10_000)
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [moved], unstableFileCount: 0, skippedFileCount: 0, errors: []
            )
        )

        let assets = try await database.mediaAssets(rootID: root.id)
        XCTAssertEqual(assets.count, 1)
        XCTAssertEqual(assets.first?.id, originalID)
        XCTAssertEqual(assets.first?.relativePath, "folder/after.mp4")
    }

    func testSamePathKeepsIdentityWhenFileIdentifierChanges() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([11])
        )
        let original = sampleAsset(relativePath: "clip.mp4", durationMS: 10_000)
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [original], unstableFileCount: 0, skippedFileCount: 0, errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        let originalAssets = try await database.mediaAssets()
        let originalID = try XCTUnwrap(originalAssets.first?.id)
        let changed = ScannedMediaAsset(
            relativePath: "clip.mp4",
            standardizedPath: "/tmp/clip.mp4",
            fileIdentifier: "replacement-file-id",
            fileSize: 2_048,
            modificationDate: Date(timeIntervalSince1970: 1_700_000_100),
            durationMS: 12_000,
            videoTrackCount: 1,
            audioTrackCount: 1,
            isPlayable: true,
            fingerprint: "replacement-fingerprint",
            status: .ready,
            errorMessage: nil
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [changed], unstableFileCount: 0, skippedFileCount: 0, errors: []
            )
        )
        let rescanned = try await database.mediaAssets()
        XCTAssertEqual(rescanned.count, 1)
        XCTAssertEqual(rescanned.first?.id, originalID)
        XCTAssertEqual(rescanned.first?.fingerprint, "replacement-fingerprint")
    }

    func testOnlineReconcilePreservesRunningJobAndExplicitRecoveryInvalidatesOldClaim() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([7, 8, 9])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clip.mp4", durationMS: 45_001)],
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
        var progress = try await database.indexingProgress()
        XCTAssertEqual(progress.total, 3)
        XCTAssertEqual(progress.pending, 3)

        let interrupted = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(interrupted.job.status, .running)
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        progress = try await database.indexingProgress()
        XCTAssertEqual(progress.running, 1)
        XCTAssertEqual(progress.pending, 2)
        let jobsAfterOnlineReconcile = try await database.indexJobs()
        XCTAssertEqual(
            jobsAfterOnlineReconcile.first(where: { $0.id == interrupted.job.id })?.attemptCount,
            1
        )

        try await database.recoverInterruptedJobs(kind: .indexSegment)
        let recovered = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(recovered.job.id, interrupted.job.id)
        XCTAssertEqual(recovered.job.attemptCount, 2)

        do {
            try await database.updateIndexJob(
                claim: interrupted.job.claimToken,
                stage: "stale-write"
            )
            XCTFail("陈旧 attempt 不应更新任务")
        } catch MediaDatabaseDerivationError.staleClaim {
            // expected
        }
        do {
            try await database.returnIndexJobToQueue(claim: interrupted.job.claimToken)
            XCTFail("陈旧 attempt 不应把新执行退回队列")
        } catch MediaDatabaseDerivationError.staleClaim {
            // expected
        }
        do {
            try await database.failIndexJob(
                claim: interrupted.job.claimToken,
                message: "stale failure"
            )
            XCTFail("陈旧 attempt 不应把新执行标记失败")
        } catch MediaDatabaseDerivationError.staleClaim {
            // expected
        }

        let output = SegmentIndexOutput(
            sourceFingerprint: recovered.asset.fingerprint,
            transcripts: [
                TranscriptSentenceDraft(
                    text: "我们在京都车站讨论晚饭。",
                    language: "Chinese",
                    startMS: 100,
                    endMS: 2_000,
                    timingSource: "forced_alignment_sentence"
                )
            ],
            ocr: [
                OCRObservationDraft(
                    text: "WELCOME 625000",
                    confidence: 0.93,
                    boxX: 0.1,
                    boxY: 0.2,
                    boxWidth: 0.3,
                    boxHeight: 0.1,
                    startMS: 500,
                    endMS: 1_500
                )
            ],
            frames: [
                SegmentFrameDraft(
                    timeMS: 500,
                    relativePath: "Frames/example/00.jpg",
                    perceptualHash: UInt64.max
                )
            ],
            embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
            asrModelID: "asr-model",
            alignerModelID: "aligner-model",
            embeddingModelID: "embedding-model",
            runtimeVersion: "test"
        )
        do {
            try await database.commitIndexOutput(
                claim: interrupted.job.claimToken,
                segmentID: interrupted.segment.id,
                output: output,
                inputVersion: "pipeline-v1"
            )
            XCTFail("陈旧 attempt 不应提交建库产物")
        } catch MediaDatabaseDerivationError.staleClaim {
            // expected
        }
        let embeddingsBeforeValidCommit = try await database.storedEmbeddings(
            modelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        XCTAssertTrue(embeddingsBeforeValidCommit.isEmpty)

        try await database.commitIndexOutput(
            claim: recovered.job.claimToken,
            segmentID: recovered.segment.id,
            output: output,
            inputVersion: "pipeline-v1"
        )

        progress = try await database.indexingProgress()
        XCTAssertEqual(progress.succeeded, 1)
        XCTAssertEqual(progress.pending, 2)
        let transcriptMatches = try await database.literalSearch(query: "京都车站")
        XCTAssertEqual(transcriptMatches.first?.segmentID, recovered.segment.id)
        let ocrMatches = try await database.literalSearch(query: "WELCOME")
        XCTAssertEqual(ocrMatches.first?.evidence.kind, .ocr)
        let embeddings = try await database.storedEmbeddings(
            modelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        XCTAssertEqual(embeddings, [StoredEmbedding(segmentID: recovered.segment.id, values: [0.6, 0.8])])
        let frames = try await database.segmentFrames(segmentID: recovered.segment.id)
        XCTAssertEqual(frames.count, 1)
        let context = try await database.searchContext(segmentID: recovered.segment.id)
        XCTAssertEqual(context?.evidence.count, 2)

        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        let reconciledProgress = try await database.indexingProgress()
        XCTAssertEqual(reconciledProgress.total, 3)

        let changedAsset = sampleAsset(
            relativePath: "clip.mp4",
            durationMS: 45_001,
            fingerprint: "changed-fingerprint"
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [changedAsset], unstableFileCount: 0, skippedFileCount: 0, errors: []
            )
        )
        let staleMatches = try await database.literalSearch(query: "京都车站")
        XCTAssertTrue(staleMatches.isEmpty)
        let staleEmbeddings = try await database.storedEmbeddings(
            modelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        XCTAssertTrue(staleEmbeddings.isEmpty)
    }

    func testStaleIndexOutputDoesNotLeavePartialEvidence() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([10])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clip.mp4", durationMS: 10_000)],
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
        let target = try unwrapTarget(try await database.claimNextIndexJob())
        let stale = SegmentIndexOutput(
            sourceFingerprint: "different-fingerprint",
            transcripts: [],
            ocr: [],
            frames: [],
            embedding: EmbeddingVector(values: [1], norm: 1),
            asrModelID: "asr",
            alignerModelID: "aligner",
            embeddingModelID: "embedding-model",
            runtimeVersion: "test"
        )
        do {
            try await database.commitIndexOutput(
                claim: target.job.claimToken,
                segmentID: target.segment.id,
                output: stale,
                inputVersion: "pipeline-v1"
            )
            XCTFail("stale output should fail")
        } catch MediaDatabaseDerivationError.sourceChanged {
            // Expected.
        }
        let embeddings = try await database.storedEmbeddings(
            modelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        XCTAssertTrue(embeddings.isEmpty)
        let matches = try await database.literalSearch(query: "anything")
        XCTAssertTrue(matches.isEmpty)
    }

    func testAssetLibraryDetailGroupsEvidencePerSegment() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([21, 22])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clip.mp4", durationMS: 45_001)],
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
        let assetValue = try await database.mediaAssets(rootID: root.id)
        let asset = try XCTUnwrap(assetValue.first)

        let empty = try await database.assetLibraryDetail(assetID: asset.id)
        XCTAssertEqual(empty.segments.map(\.segment.ordinal), [0, 1, 2])
        XCTAssertTrue(empty.segments.allSatisfy { !$0.isIndexed })
        XCTAssertTrue(empty.transcripts.isEmpty)
        XCTAssertTrue(empty.ocr.isEmpty)

        let target = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(target.segment.ordinal, 0)
        let output = SegmentIndexOutput(
            sourceFingerprint: target.asset.fingerprint,
            transcripts: [
                TranscriptSentenceDraft(
                    text: "第一句话。",
                    language: "Chinese",
                    startMS: 100,
                    endMS: 900,
                    timingSource: "forced_alignment_sentence"
                ),
                TranscriptSentenceDraft(
                    text: "第二句话。",
                    language: "Chinese",
                    startMS: 1_000,
                    endMS: 2_000,
                    timingSource: "forced_alignment_sentence"
                )
            ],
            ocr: [
                OCRObservationDraft(
                    text: "WELCOME",
                    confidence: 0.9,
                    boxX: 0.1,
                    boxY: 0.2,
                    boxWidth: 0.3,
                    boxHeight: 0.1,
                    startMS: 500,
                    endMS: 1_500
                )
            ],
            frames: [
                SegmentFrameDraft(timeMS: 0, relativePath: "Frames/a/00.jpg", perceptualHash: 1),
                SegmentFrameDraft(timeMS: 1_000, relativePath: "Frames/a/01.jpg", perceptualHash: 2)
            ],
            embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
            asrModelID: "asr-model",
            alignerModelID: "aligner-model",
            embeddingModelID: "embedding-model",
            runtimeVersion: "test"
        )
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: output,
            inputVersion: "pipeline-v1"
        )

        let detail = try await database.assetLibraryDetail(assetID: asset.id)
        XCTAssertEqual(detail.indexedSegmentCount, 1)
        XCTAssertEqual(detail.segments.first?.isIndexed, true)
        XCTAssertEqual(detail.segments.first?.frameCount, 2)
        let transcripts = try XCTUnwrap(detail.transcriptsBySegment[target.segment.id])
        XCTAssertEqual(transcripts.map(\.text), ["第一句话。", "第二句话。"])
        XCTAssertEqual(transcripts.first?.timingSource, "forced_alignment_sentence")
        XCTAssertEqual(transcripts.first?.language, "Chinese")
        let ocr = try XCTUnwrap(detail.ocrBySegment[target.segment.id])
        XCTAssertEqual(ocr.map(\.text), ["WELCOME"])
        XCTAssertEqual(ocr.first?.confidence ?? 0, 0.9, accuracy: 0.0001)
    }

    func testDescribeJobsReconcileClaimAndRequeue() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([31, 32])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clip.mp4", durationMS: 45_001)],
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

        // 未建库的片段不应该进描述队列。
        try await database.reconcileDescribeJobs()
        var describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.total, 0)

        // 建库一个片段后，只有该片段进入描述队列。
        let target = try unwrapTarget(try await database.claimNextIndexJob())
        let output = SegmentIndexOutput(
            sourceFingerprint: target.asset.fingerprint,
            transcripts: [],
            ocr: [],
            frames: [
                SegmentFrameDraft(timeMS: 0, relativePath: "Frames/a/00.jpg", perceptualHash: 1)
            ],
            embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
            asrModelID: "asr-model",
            alignerModelID: "aligner-model",
            embeddingModelID: "embedding-model",
            runtimeVersion: "test"
        )
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: output,
            inputVersion: "pipeline-v1"
        )
        try await database.reconcileDescribeJobs()
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.total, 1)
        XCTAssertEqual(describeProgress.pending, 1)

        let describeTarget = try unwrapTarget(try await database.claimNextDescribeJob())
        XCTAssertEqual(describeTarget.segment.id, target.segment.id)
        try await database.reconcileDescribeJobs()
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.running, 1)
        let jobsWhileDescribing = try await database.indexJobs()
        XCTAssertEqual(
            jobsWhileDescribing.first(where: { $0.id == describeTarget.job.id })?.attemptCount,
            describeTarget.job.attemptCount
        )

        // 保存描述与完成任务原子提交；配置变化（换模型/改 prompt）不自动重跑。
        try await commitTestDescription(database: database, target: describeTarget)
        try await database.reconcileDescribeJobs()
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.pending, 0)
        let currentStale = try await database.staleDescriptionAssetCount(
            descriptionModelID: "description-model",
            promptVersion: "prompt-v1"
        )
        XCTAssertEqual(currentStale, 0)
        let otherModelStale = try await database.staleDescriptionAssetCount(
            descriptionModelID: "other-model",
            promptVersion: "prompt-v1"
        )
        XCTAssertEqual(otherModelStale, 1)
        let latest = try await database.latestDescription(segmentID: target.segment.id)
        XCTAssertEqual(latest?.modelID, "description-model")
        let descriptions = try await database.latestDescriptions(assetID: target.asset.id)
        XCTAssertEqual(descriptions.count, 1)
        XCTAssertEqual(descriptions[target.segment.id]?.description.summary, "概要")

        // 描述了但没保存（例如模型失败）时任务标记失败，可重试。
        try await database.requeueDescription(segmentID: target.segment.id)
        let retryTarget = try unwrapTarget(try await database.claimNextDescribeJob())
        try await database.failIndexJob(
            claim: retryTarget.job.claimToken,
            message: "模型不可用"
        )
        try await database.retryFailedJobs(kind: .describeSegment)
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.pending, 1)
        XCTAssertEqual(describeProgress.failed, 0)

        // 全库手动刷新：只重跑配置过期的描述。
        try await database.requeueStaleDescriptions(
            descriptionModelID: "other-model",
            promptVersion: "prompt-v1"
        )
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.pending, 1)
        let afterStaleRefresh = try await database.latestDescription(segmentID: target.segment.id)
        XCTAssertNil(afterStaleRefresh)

        // 视频级手动重跑：清空该视频描述并把任务重置。
        let claimed = try unwrapTarget(try await database.claimNextDescribeJob())
        try await commitTestDescription(database: database, target: claimed)
        try await database.requeueAssetDescriptions(assetID: target.asset.id)
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.pending, 1)
        let afterAssetRefresh = try await database.latestDescription(segmentID: target.segment.id)
        XCTAssertNil(afterAssetRefresh)
    }

    func testRemoveRootCascadesAllDerivedData() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([41, 42])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clip.mp4", durationMS: 45_001)],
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
        let target = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: target.asset.fingerprint,
                transcripts: [
                    TranscriptSentenceDraft(
                        text: "一句话。",
                        language: "Chinese",
                        startMS: 0,
                        endMS: 1_000,
                        timingSource: "forced_alignment_sentence"
                    )
                ],
                ocr: [.init(text: "画面文字", confidence: 0.95, boxX: 0, boxY: 0, boxWidth: 1,
                            boxHeight: 1, startMS: 0, endMS: 1_000)],
                frames: [
                    SegmentFrameDraft(timeMS: 0, relativePath: "Frames/x/00.jpg", perceptualHash: 1)
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )

        let description = try unwrapTarget(try await database.claimNextDescribeJob())
        try await commitTestDescription(database: database, target: description)
        let raw = try SQLiteConnection(url: temporary.url.appending(path: "test.sqlite"))
        try raw.execute("PRAGMA foreign_keys=ON")
        // Reopen a v11 database with an old child trigger, then exercise direct
        // deletion, rollback and parent cascade using the actual FTS rows.
        try raw.execute("""
            DROP TRIGGER segment_delete_fts;
            DROP TRIGGER transcript_segment_delete_fts;
            CREATE TRIGGER transcript_segment_delete_fts AFTER DELETE ON transcript_segment BEGIN
              DELETE FROM evidence_fts WHERE evidence_type='transcript' AND evidence_id=old.id;
            END;
            """)
        _ = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        func count(_ type: String) throws -> Int64 {
            let query = try raw.prepare("SELECT count(*) FROM evidence_fts WHERE evidence_type = ?")
            try query.bind(.text(type), at: 1)
            _ = try query.step()
            return query.integer(at: 0)
        }
        for (table, kind) in [("transcript_segment", "transcript"), ("ocr_observation", "ocr"),
                              ("segment_description", "visual")] {
            XCTAssertGreaterThan(try count(kind), 0)
            try raw.execute("BEGIN; DELETE FROM \(table)")
            XCTAssertEqual(try count(kind), 0)
            try raw.execute("ROLLBACK")
            XCTAssertGreaterThan(try count(kind), 0)
        }
        try await database.removeLibraryRoot(id: root.id)
        for kind in ["transcript", "ocr", "visual"] { XCTAssertEqual(try count(kind), 0) }

        let roots = try await database.libraryRoots()
        XCTAssertTrue(roots.isEmpty)
        let assets = try await database.mediaAssets()
        XCTAssertTrue(assets.isEmpty)
        let matches = try await database.literalSearch(query: "一句话")
        XCTAssertTrue(matches.isEmpty)
        let embeddings = try await database.storedEmbeddings(
            modelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        XCTAssertTrue(embeddings.isEmpty)
        let framePaths = try await database.referencedFrameRelativePaths()
        XCTAssertTrue(framePaths.isEmpty)
        let progress = try await database.indexingProgress()
        XCTAssertEqual(progress.total, 0)
    }

    func testBookmarkRenewalCannotRecreateRemovedRoot() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([1, 2, 3])
        )

        try await database.removeLibraryRoot(id: root.id)
        try await database.updateLibraryRootBookmark(id: root.id, bookmark: Data([4, 5, 6]))

        let roots = try await database.libraryRoots()
        XCTAssertTrue(roots.isEmpty)
    }

    func testRemovedAssetStaysExcludedAcrossRescan() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([43, 44])
        )
        let asset = sampleAsset(relativePath: "clip.mp4", durationMS: 45_001)
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [asset],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        let scannedValue = try await database.mediaAssets(rootID: root.id)
        let scanned = try XCTUnwrap(scannedValue.first)

        try await database.removeAsset(assetID: scanned.id)
        var assets = try await database.mediaAssets()
        XCTAssertTrue(assets.isEmpty)
        var segments = try await database.segments(assetID: scanned.id)
        XCTAssertTrue(segments.isEmpty)

        // 文件仍在目录中：重新扫描后依然保持排除，不重建片段。
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [asset],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        assets = try await database.mediaAssets()
        XCTAssertTrue(assets.isEmpty)
        segments = try await database.segments(assetID: scanned.id)
        XCTAssertTrue(segments.isEmpty)

        // 撤销排除后恢复可见，由语义分片生产者重建片段。
        try await database.restoreAsset(assetID: scanned.id)
        assets = try await database.mediaAssets()
        XCTAssertEqual(assets.count, 1)
        segments = try await database.segments(assetID: scanned.id)
        XCTAssertTrue(segments.isEmpty, "撤销排除也不能恢复新 V1 占位段")
        _ = try await database.reconcileSegmentationJobs(algorithmVersion: "restore-test")
        guard case .target(let restored) = try await database.claimNextSegmentationJob() else {
            return XCTFail("撤销排除后必须能重新分片")
        }
        try await database.commitSegmentation(
            claim: restored.job.claimToken,
            assetID: scanned.id,
            sourceFingerprint: scanned.fingerprint,
            algorithmVersion: "restore-test",
            parametersJSON: "{\"algorithm_version\":\"restore-test\"}",
            segments: [
                .init(startMS: 0, endMS: 15_000),
                .init(startMS: 15_000, endMS: 30_000),
                .init(startMS: 30_000, endMS: 45_001)
            ]
        )
        segments = try await database.segments(assetID: scanned.id)
        XCTAssertEqual(segments.count, 3)
    }

    func testRequeueResetsFinishedJobsAndCachedDescription() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([45, 46])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clip.mp4", durationMS: 20_000)],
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
        let target = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: target.asset.fingerprint,
                transcripts: [],
                ocr: [],
                frames: [
                    SegmentFrameDraft(timeMS: 0, relativePath: "Frames/y/00.jpg", perceptualHash: 1)
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )
        try await database.reconcileDescribeJobs()
        let describeTarget = try unwrapTarget(try await database.claimNextDescribeJob())
        try await commitTestDescription(
            database: database,
            target: describeTarget,
            inputVersion: "irrelevant"
        )
        var indexProgress = try await database.indexingProgress()
        XCTAssertEqual(indexProgress.succeeded, 1)
        var describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.succeeded, 1)

        try await database.requeueAssetIndexJobs(assetID: target.asset.id)
        indexProgress = try await database.indexingProgress()
        XCTAssertEqual(indexProgress.pending, 1)

        try await database.requeueDescription(segmentID: target.segment.id)
        describeProgress = try await database.describeProgress()
        XCTAssertEqual(describeProgress.pending, 1)
        let cached = try await database.cachedDescription(
            segmentID: target.segment.id,
            inputVersion: "irrelevant"
        )
        XCTAssertNil(cached)
    }

    func testEvidenceLaneBecomesIdleWhenOnlyDescriptionsRemain() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([71, 72])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "only.mp4", durationMS: 20_000)],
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
        let target = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: target.asset.fingerprint,
                transcripts: [],
                ocr: [],
                frames: [
                    SegmentFrameDraft(timeMS: 0, relativePath: "Frames/idle/00.jpg", perceptualHash: 1)
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )
        try await database.reconcileDescribeJobs()

        let evidenceClaim = try await database.claimNextIndexJob()
        XCTAssertEqual(evidenceClaim, .idle)
        let description = try unwrapTarget(try await database.claimNextDescribeJob())
        XCTAssertEqual(description.asset.id, target.asset.id)
    }

    func testAllLanesStayOnOneAssetUntilItsDescriptionCompletes() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([51, 52])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    sampleAsset(
                        relativePath: "a.mp4",
                        durationMS: 20_000,
                        fileIdentifier: "file-a"
                    ),
                    sampleAsset(
                        relativePath: "b.mp4",
                        durationMS: 20_000,
                        fileIdentifier: "file-b"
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

        // 证据车道先认领 a.mp4。
        let first = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(first.asset.relativePath, "a.mp4")

        // a 的证据提交、描述入队。
        try await database.commitIndexOutput(
            claim: first.job.claimToken,
            segmentID: first.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: first.asset.fingerprint,
                transcripts: [],
                ocr: [],
                frames: [
                    SegmentFrameDraft(timeMS: 0, relativePath: "Frames/g/00.jpg", perceptualHash: 1)
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )
        try await database.reconcileDescribeJobs()
        let describeTarget = try unwrapTarget(try await database.claimNextDescribeJob())
        XCTAssertEqual(describeTarget.asset.relativePath, "a.mp4")

        // a 的描述仍在 running 时，后续视频不能抢跑。
        let blockedClaim = try await database.claimNextIndexJob()
        XCTAssertEqual(blockedClaim, .idle)
        let progress = try await database.describeProgress()
        XCTAssertEqual(progress.running, 1)

        try await commitTestDescription(database: database, target: describeTarget)

        // a 的所有工作完成后，证据车道才进入 b。
        let second = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(second.asset.relativePath, "b.mp4")

        try await database.commitIndexOutput(
            claim: second.job.claimToken,
            segmentID: second.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: second.asset.fingerprint,
                transcripts: [],
                ocr: [],
                frames: [
                    SegmentFrameDraft(
                        timeMS: 0,
                        relativePath: "Frames/g/01.jpg",
                        perceptualHash: 2
                    )
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )
        try await database.reconcileDescribeJobs()
        try await database.requeueSegmentIndexJob(segmentID: first.segment.id)

        // 即使更早路径 a 被临时重排，持有 b 本地缓存时仍须先完成 b。
        let blockedByCachedAsset = try await database.claimNextIndexJob(
            restrictToAssetID: second.asset.id
        )
        XCTAssertEqual(blockedByCachedAsset, .idle)
        let secondDescription = try unwrapTarget(
            try await database.claimNextDescribeJob(restrictToAssetID: second.asset.id)
        )
        XCTAssertEqual(secondDescription.asset.relativePath, "b.mp4")
    }

    func testRunningUnavailableAssetKeepsOwnershipBeforeCacheMaterializes() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([91])
        )
        let firstAsset = sampleAsset(
            relativePath: "a.mp4",
            durationMS: 10_000,
            fingerprint: "a-fingerprint",
            fileIdentifier: "a-file"
        )
        let secondAsset = sampleAsset(
            relativePath: "b.mp4",
            durationMS: 10_000,
            fingerprint: "b-fingerprint",
            fileIdentifier: "b-file"
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [firstAsset, secondAsset],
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
        let running = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(running.asset.relativePath, "a.mp4")

        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [secondAsset],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        let ownerWhileUnavailable = try await database.activeProcessingAssetID()
        XCTAssertEqual(ownerWhileUnavailable, running.asset.id)
        let blocked = try await database.claimNextIndexJob()
        XCTAssertEqual(blocked, .idle)

        try await database.returnIndexJobToQueue(
            claim: running.job.claimToken,
            stage: "target_unavailable"
        )
        let next = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(next.asset.relativePath, "b.mp4")
    }

    func testEmbeddingOnlyRefreshKeepsOrderedEvidenceAndRejectsUnprovenReuse() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([81, 82])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "revision.mp4", durationMS: 20_000)],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        try await database.seedLegacySegmentsForTesting()
        let configuration = migrationConfiguration(root: temporary.url)
        let version = SegmentIndexer.inputVersion(for: configuration, kind: .video, embeddingID: "old")
        try await database.reconcileIndexJobs(embeddingModelID: "old", inputVersion: version)
        let first = try unwrapTarget(try await database.claimNextIndexJob())
        let rows = (0..<13).map {
            TranscriptSentenceDraft(text: "证据 \($0)", language: "zh", startMS: Int64($0), endMS: 100,
                                    timingSource: "coarse")
        }
        let frame = SegmentFrameDraft(timeMS: 5, relativePath: "small.jpg", perceptualHash: 1)
        let url = temporary.url.appending(path: frame.relativePath)
        try Data([3, 4, 5]).write(to: url)
        let frames = [FrameSample(timeMS: 5, imageURL: url, perceptualHash: 1)]
        func digest(_ transcripts: [TranscriptSentenceDraft]) throws -> String {
            try EvidenceReuse.digest(source: "sha", segment: first.segment, frames: frames,
                                     thumbnails: [frame], workRoot: temporary.url, transcripts: transcripts, ocr: [])
        }
        let proof = try digest(rows)
        func output(_ id: String) -> SegmentIndexOutput {
            .init(sourceFingerprint: first.asset.fingerprint, transcripts: rows, ocr: [], frames: [frame],
                  embedding: .init(values: [0.6, 0.8], norm: 1), asrModelID: configuration.asr.derivationID,
                  alignerModelID: configuration.aligner.derivationID, embeddingModelID: id,
                  runtimeVersion: SegmentIndexer.runtimeVersion)
        }
        try await database.commitVerifiedIndexOutput(
            claim: first.job.claimToken, segmentID: first.segment.id, output: output("old"),
            inputVersion: version, evidenceDigest: proof, reuse: nil
        )
        let desc = try unwrapTarget(try await database.claimNextDescribeJob())
        let inference = VerifiedDescription(value: .init(summary: "原始画面", visibleDetails: [], uncertainty: []),
                                            requestDigest: "proof", reusedRunID: nil, proof: "local-response")
        func commitDescription(_ target: SegmentIndexTarget, _ value: VerifiedDescription) async throws {
            try await database.commitVerifiedDescription(
                claim: target.job.claimToken, segmentID: target.segment.id, sourceFingerprint: target.asset.fingerprint,
                expectedInputRevision: try XCTUnwrap(target.descriptionInputRevision),
                modelID: "vision", runtimeVersion: SegmentIndexer.runtimeVersion, promptVersion: "prompt",
                inputVersion: "same", inference: value
            )
        }
        try await commitDescription(desc, inference)
        let changed = migrationConfiguration(root: temporary.url, asrModelID: "other")
        let miss = try await database.previousEvidence(target: first, configuration: changed)
        XCTAssertNil(miss)
        let newID = configuration.embedding.derivationID
        let newVersion = SegmentIndexer.inputVersion(for: configuration)
        try await database.reconcileIndexJobs(embeddingModelID: newID, inputVersion: newVersion)
        let next = try unwrapTarget(try await database.claimNextIndexJob())
        let old = try await database.previousEvidence(target: next, configuration: configuration)
        let reuse = try XCTUnwrap(old)
        XCTAssertEqual(reuse.transcripts, rows)
        XCTAssertEqual(try digest(reuse.transcripts), reuse.digest)
        var timing = rows
        timing[0] = .init(text: rows[0].text, language: "zh", startMS: 2, endMS: 100, timingSource: "coarse")
        XCTAssertNotEqual(try digest(timing), proof)
        try Data([3, 4, 6]).write(to: url)
        XCTAssertNotEqual(try digest(rows), proof)
        try Data([3, 4, 5]).write(to: url)
        try await database.commitVerifiedIndexOutput(
            claim: next.job.claimToken, segmentID: next.segment.id, output: output(newID),
            inputVersion: newVersion, evidenceDigest: proof, reuse: reuse
        )
        let stale = try await database.cachedDescription(segmentID: next.segment.id, inputVersion: "same")
        XCTAssertNil(stale)
        let second = try unwrapTarget(try await database.claimNextDescribeJob())
        let previous = try await database.descriptionReuseCandidate(
            segmentID: next.segment.id, fingerprint: next.asset.fingerprint, modelID: "vision", promptVersion: "prompt"
        )
        let candidate = try XCTUnwrap(previous)
        XCTAssertEqual(candidate.proof, "local-response")
        do {
            try await commitDescription(second, .init(value: candidate.value, requestDigest: candidate.digest,
                                                       reusedRunID: candidate.runID, proof: "changed"))
            XCTFail("旧记录已变化时不能沿用复用证明")
        } catch MediaDatabaseDerivationError.descriptionInputChanged {}
        do {
            try await commitDescription(second, .init(value: candidate.value, requestDigest: "bad",
                                                       reusedRunID: candidate.runID, proof: candidate.proof))
            XCTFail("修改后的请求不得绑定旧描述")
        } catch MediaDatabaseDerivationError.descriptionInputChanged {}
        try await commitDescription(second, .init(value: candidate.value, requestDigest: candidate.digest,
                                                   reusedRunID: candidate.runID, proof: candidate.proof))
        try await database.reconcileDescribeJobs()
        let progress = try await database.describeProgress()
        XCTAssertEqual(progress.pending, 0)
        let results = try await database.literalSearch(query: "原始画面", limit: 100)
        XCTAssertEqual(results.count, 1)
        let lookup = try await database.searchContext(segmentID: next.segment.id)
        XCTAssertEqual(lookup?.evidence.count, 13)
        try await database.requeueDescription(segmentID: next.segment.id)
        let manual = try await database.descriptionReuseCandidate(
            segmentID: next.segment.id, fingerprint: next.asset.fingerprint, modelID: "vision", promptVersion: "prompt"
        )
        XCTAssertNil(manual)
    }

    func testDescriptionCommitRejectsChangedEvidenceRevision() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([81, 82])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "revision.mp4", durationMS: 20_000)],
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
        let firstEvidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: firstEvidence.job.claimToken,
            segmentID: firstEvidence.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: firstEvidence.asset.fingerprint,
                transcripts: [],
                ocr: [],
                frames: [
                    SegmentFrameDraft(
                        timeMS: 0,
                        relativePath: "Frames/revision/old.jpg",
                        perceptualHash: 1
                    )
                ],
                embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )
        try await database.reconcileDescribeJobs()
        let staleDescription = try unwrapTarget(try await database.claimNextDescribeJob())
        let staleRevision = try XCTUnwrap(staleDescription.descriptionInputRevision)

        try await database.requeueSegmentIndexJob(segmentID: firstEvidence.segment.id)
        let refreshedEvidence = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: refreshedEvidence.job.claimToken,
            segmentID: refreshedEvidence.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: refreshedEvidence.asset.fingerprint,
                transcripts: [
                    TranscriptSentenceDraft(
                        text: "新的证据",
                        language: "Chinese",
                        startMS: 0,
                        endMS: 1_000,
                        timingSource: "asr_block_fallback"
                    )
                ],
                ocr: [],
                frames: [
                    SegmentFrameDraft(
                        timeMS: 1_000,
                        relativePath: "Frames/revision/new.jpg",
                        perceptualHash: 2
                    )
                ],
                embedding: EmbeddingVector(values: [0.8, 0.6], norm: 1),
                asrModelID: "asr-model",
                alignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                runtimeVersion: "test"
            ),
            inputVersion: "pipeline-v1"
        )
        let currentRevisionValue = try await database.descriptionInputRevision(
            segmentID: firstEvidence.segment.id
        )
        let currentRevision = try XCTUnwrap(currentRevisionValue)
        XCTAssertNotEqual(currentRevision, staleRevision)

        do {
            try await commitTestDescription(database: database, target: staleDescription)
            XCTFail("旧证据生成的描述不应覆盖新证据")
        } catch MediaDatabaseDerivationError.descriptionInputChanged {
            // expected
        }
        let rejectedDescription = try await database.latestDescription(
            segmentID: firstEvidence.segment.id
        )
        XCTAssertNil(rejectedDescription)

        try await database.returnIndexJobToQueue(
            claim: staleDescription.job.claimToken,
            stage: "input_changed"
        )
        let refreshedDescription = try unwrapTarget(try await database.claimNextDescribeJob())
        XCTAssertEqual(refreshedDescription.descriptionInputRevision, currentRevision)
        XCTAssertEqual(
            refreshedDescription.job.attemptCount,
            staleDescription.job.attemptCount + 1
        )
    }

    func testDescriptionReconcileUsesEvidenceRevisionInsteadOfWallClock() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([91, 92])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "clock.mp4", durationMS: 20_000)],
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
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        let firstEvidence = try unwrapTarget(try await database.claimNextIndexJob(now: timestamp))
        try await database.commitIndexOutput(
            claim: firstEvidence.job.claimToken,
            segmentID: firstEvidence.segment.id,
            output: testIndexOutput(
                fingerprint: firstEvidence.asset.fingerprint,
                framePath: "Frames/clock/old.jpg"
            ),
            inputVersion: "pipeline-v1",
            now: timestamp
        )
        try await database.reconcileDescribeJobs(now: timestamp)
        let firstDescription = try unwrapTarget(
            try await database.claimNextDescribeJob(now: timestamp)
        )
        try await commitTestDescription(
            database: database,
            target: firstDescription,
            now: timestamp
        )

        // Simulate equal timestamps or a wall-clock rollback: only the immutable
        // derivation revision can prove that the evidence changed.
        try await database.requeueSegmentIndexJob(
            segmentID: firstEvidence.segment.id,
            now: timestamp
        )
        let refreshedEvidence = try unwrapTarget(
            try await database.claimNextIndexJob(now: timestamp)
        )
        try await database.commitIndexOutput(
            claim: refreshedEvidence.job.claimToken,
            segmentID: refreshedEvidence.segment.id,
            output: testIndexOutput(
                fingerprint: refreshedEvidence.asset.fingerprint,
                framePath: "Frames/clock/new.jpg"
            ),
            inputVersion: "pipeline-v1",
            now: timestamp.addingTimeInterval(-60)
        )
        try await database.reconcileDescribeJobs(now: timestamp)

        let progress = try await database.describeProgress()
        XCTAssertEqual(progress.pending, 1)
        let refreshedDescription = try unwrapTarget(
            try await database.claimNextDescribeJob(now: timestamp)
        )
        XCTAssertNotEqual(
            refreshedDescription.descriptionInputRevision,
            firstDescription.descriptionInputRevision
        )
    }

    func testReconcileAdoptsCurrentLegacyDescriptionWithoutModelRequeue() async throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "test.sqlite")
        let database = try MediaDatabase(url: url)
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([93, 94])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "legacy-current.mp4", durationMS: 20_000)],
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
        let evidenceTime = Date(timeIntervalSince1970: 1_700_000_000)
        let evidence = try unwrapTarget(
            try await database.claimNextIndexJob(now: evidenceTime)
        )
        try await database.commitIndexOutput(
            claim: evidence.job.claimToken,
            segmentID: evidence.segment.id,
            output: testIndexOutput(
                fingerprint: evidence.asset.fingerprint,
                framePath: "Frames/legacy/current.jpg"
            ),
            inputVersion: "pipeline-v1",
            now: evidenceTime
        )
        try await database.reconcileDescribeJobs(now: evidenceTime)
        let description = try unwrapTarget(
            try await database.claimNextDescribeJob(now: evidenceTime)
        )
        try await commitTestDescription(
            database: database,
            target: description,
            now: evidenceTime.addingTimeInterval(10)
        )
        let expectedRevision = try XCTUnwrap(description.descriptionInputRevision)

        // Reproduce the shipped regression: an old description had no stored
        // revision and its already-complete job was changed to pending.
        do {
            let raw = try SQLiteConnection(url: url)
            try raw.execute(
                """
                UPDATE derivation_run
                SET parameters_json = json_remove(parameters_json, '$.input_revision')
                WHERE kind = 'description'
                """
            )
            try raw.execute(
                """
                UPDATE job
                SET status = 'pending', checkpoint_json = '{"stage":"description_outdated"}'
                WHERE kind = 'describe_segment'
                """
            )
        }

        try await database.reconcileDescribeJobs(
            now: evidenceTime.addingTimeInterval(20)
        )

        let progress = try await database.describeProgress()
        XCTAssertEqual(progress.succeeded, 1)
        XCTAssertEqual(progress.pending, 0)
        let retained = try await database.latestDescription(segmentID: evidence.segment.id)
        XCTAssertNotNil(retained)
        let storedRevision: String?
        do {
            let raw = try SQLiteConnection(url: url)
            let statement = try raw.prepare(
                """
                SELECT json_extract(dr.parameters_json, '$.input_revision')
                FROM segment_description d
                JOIN derivation_run dr ON dr.id = d.derivation_run_id
                WHERE d.segment_id = ?
                """
            )
            try statement.bind(.text(evidence.segment.id), at: 1)
            storedRevision = try statement.step() ? statement.text(at: 0) : nil
        }
        XCTAssertEqual(storedRevision, expectedRevision)
    }

    func testReconcileDoesNotAdoptLegacyDescriptionOlderThanEvidence() async throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "test.sqlite")
        let database = try MediaDatabase(url: url)
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([95, 96])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [sampleAsset(relativePath: "legacy-stale.mp4", durationMS: 20_000)],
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
        let initialTime = Date(timeIntervalSince1970: 1_700_000_000)
        let initialEvidence = try unwrapTarget(
            try await database.claimNextIndexJob(now: initialTime)
        )
        try await database.commitIndexOutput(
            claim: initialEvidence.job.claimToken,
            segmentID: initialEvidence.segment.id,
            output: testIndexOutput(
                fingerprint: initialEvidence.asset.fingerprint,
                framePath: "Frames/legacy/stale-old.jpg"
            ),
            inputVersion: "pipeline-v1",
            now: initialTime
        )
        try await database.reconcileDescribeJobs(now: initialTime)
        let oldDescription = try unwrapTarget(
            try await database.claimNextDescribeJob(now: initialTime)
        )
        try await commitTestDescription(
            database: database,
            target: oldDescription,
            now: initialTime.addingTimeInterval(10)
        )
        do {
            let raw = try SQLiteConnection(url: url)
            try raw.execute(
                """
                UPDATE derivation_run
                SET parameters_json = json_remove(parameters_json, '$.input_revision')
                WHERE kind = 'description'
                """
            )
        }

        let refreshedTime = initialTime.addingTimeInterval(60)
        try await database.requeueSegmentIndexJob(
            segmentID: initialEvidence.segment.id,
            now: refreshedTime
        )
        let refreshedEvidence = try unwrapTarget(
            try await database.claimNextIndexJob(now: refreshedTime)
        )
        try await database.commitIndexOutput(
            claim: refreshedEvidence.job.claimToken,
            segmentID: refreshedEvidence.segment.id,
            output: testIndexOutput(
                fingerprint: refreshedEvidence.asset.fingerprint,
                framePath: "Frames/legacy/stale-new.jpg"
            ),
            inputVersion: "pipeline-v1",
            now: refreshedTime
        )

        try await database.reconcileDescribeJobs(
            now: refreshedTime.addingTimeInterval(1)
        )

        let progress = try await database.describeProgress()
        XCTAssertEqual(progress.pending, 1)
        XCTAssertEqual(progress.succeeded, 0)
        let retained = try await database.latestDescription(segmentID: initialEvidence.segment.id)
        XCTAssertNotNil(retained)
    }

    func testRequeueStaleDescriptionsPreservesCurrentDescriptionsAndJobs() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "test.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporary.url.path,
            bookmark: Data([101, 102])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    sampleAsset(
                        relativePath: "current.mp4",
                        durationMS: 20_000,
                        fingerprint: "current-fingerprint",
                        fileIdentifier: "current-file"
                    ),
                    sampleAsset(
                        relativePath: "stale.mp4",
                        durationMS: 20_000,
                        fingerprint: "stale-fingerprint",
                        fileIdentifier: "stale-file"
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
        var currentSegmentID = ""
        var staleSegmentID = ""
        for frameName in ["current", "stale"] {
            let target = try unwrapTarget(try await database.claimNextIndexJob())
            try await database.commitIndexOutput(
                claim: target.job.claimToken,
                segmentID: target.segment.id,
                output: testIndexOutput(
                    fingerprint: target.asset.fingerprint,
                    framePath: "Frames/selective/\(frameName).jpg"
                ),
                inputVersion: "pipeline-v1"
            )
            let description = try unwrapTarget(try await database.claimNextDescribeJob())
            XCTAssertEqual(description.segment.id, target.segment.id)
            if target.asset.relativePath == "current.mp4" {
                currentSegmentID = target.segment.id
                try await commitTestDescription(database: database, target: description)
            } else {
                staleSegmentID = target.segment.id
                try await commitTestDescription(
                    database: database,
                    target: description,
                    modelID: "old-description-model"
                )
            }
        }

        try await database.requeueStaleDescriptions(
            descriptionModelID: "description-model",
            promptVersion: "prompt-v1"
        )

        let currentDescription = try await database.latestDescription(segmentID: currentSegmentID)
        let staleDescription = try await database.latestDescription(segmentID: staleSegmentID)
        XCTAssertNotNil(currentDescription)
        XCTAssertNil(staleDescription)
        let jobs = try await database.indexJobs()
        XCTAssertEqual(
            jobs.first { $0.segmentID == currentSegmentID && $0.status == .succeeded }?.status,
            .succeeded
        )
        XCTAssertEqual(
            jobs.first { $0.segmentID == staleSegmentID && $0.status == .pending }?.status,
            .pending
        )
    }

    // MARK: 处理队列（媒体库顺序即处理优先级）

    /// 建立多根测试库：每个名字一个媒体库，各含一个 10 秒、可直接建库的
    /// 视频（单段），相对路径即名字，保证库内字母序确定。
    private func makeLibraryWithQueuedRoots(
        _ url: URL,
        rootNames: [String]
    ) async throws -> (database: MediaDatabase, roots: [LibraryRootRecord]) {
        let database = try MediaDatabase(url: url)
        var roots: [LibraryRootRecord] = []
        for (index, name) in rootNames.enumerated() {
            let root = try await database.addLibraryRoot(
                path: temporaryChildPath(url, name: "root-\(name)"),
                bookmark: Data([UInt8(index + 1)])
            )
            try await database.applyScan(
                rootID: root.id,
                result: MediaScanResult(
                    assets: [sampleAsset(
                        relativePath: "\(name).mp4",
                        durationMS: 10_000,
                        fingerprint: "\(name)-fingerprint",
                        fileIdentifier: "\(name)-file"
                    )],
                    unstableFileCount: 0,
                    skippedFileCount: 0,
                    errors: []
                )
            )
            try await database.seedLegacySegmentsForTesting()
            roots.append(root)
        }
        try await database.reconcileIndexJobs(
            embeddingModelID: "embedding-model",
            inputVersion: "pipeline-v1"
        )
        return (database, roots)
    }

    private func temporaryChildPath(_ url: URL, name: String) -> String {
        url.deletingLastPathComponent().appending(path: name).path
    }

    private func assetID(
        _ database: MediaDatabase,
        relativePath: String
    ) async throws -> String {
        let assets = try await database.mediaAssets()
        return try XCTUnwrap(assets.first { $0.relativePath == relativePath }.map(\.id))
    }

    func testMigrationBackfillsProcessingRankInCreatedOrder() async throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "queue.sqlite")
        var database: MediaDatabase? = try await makeLibraryWithQueuedRoots(
            url,
            rootNames: ["a", "b", "c"]
        ).database
        database = nil

        do {
            let legacy = try SQLiteConnection(url: url)
            try legacy.execute("PRAGMA user_version = 10")
        }

        let migrated = try MediaDatabase(url: url)
        let roots = try await migrated.libraryRoots()
        let migratedVersion = try await migrated.schemaVersion()
        XCTAssertEqual(migratedVersion, 11)
        // 回填按 created_at、path 排序，与既有展示顺序一致。
        XCTAssertEqual(
            roots.map(\.processingRank),
            roots.map(\.processingRank).sorted()
        )
        XCTAssertEqual(Set(roots.map(\.processingRank)), Set([0, 1, 2]))
    }

    func testNewLibraryRootsAppendToQueueTailAndUpsertKeepsRank() async throws {
        let temporary = try TemporaryDirectory()
        let url = temporary.url.appending(path: "queue.sqlite")
        let database = try MediaDatabase(url: url)
        let firstPath = temporaryChildPath(url, name: "root-first")
        let first = try await database.addLibraryRoot(path: firstPath, bookmark: Data([1]))
        let second = try await database.addLibraryRoot(
            path: temporaryChildPath(url, name: "root-second"),
            bookmark: Data([2])
        )
        XCTAssertEqual(first.processingRank, 0)
        XCTAssertEqual(second.processingRank, 1)

        // 同一路径重连（bookmark 续期）不得重置 rank。
        let reconnected = try await database.addLibraryRoot(path: firstPath, bookmark: Data([9]))
        XCTAssertEqual(reconnected.id, first.id)
        XCTAssertEqual(reconnected.processingRank, 0)

        let third = try await database.addLibraryRoot(
            path: temporaryChildPath(url, name: "root-third"),
            bookmark: Data([3])
        )
        XCTAssertEqual(third.processingRank, 2)
    }

    func testProcessingFollowsLibraryQueueOrderAndFrontMoveWins() async throws {
        let temporary = try TemporaryDirectory()
        let (database, roots) = try await makeLibraryWithQueuedRoots(
            temporary.url.appending(path: "queue.sqlite"),
            rootNames: ["a", "b", "c"]
        )
        XCTAssertEqual(roots.map(\.processingRank), [0, 1, 2])
        let aID = try await assetID(database, relativePath: "a.mp4")
        let cID = try await assetID(database, relativePath: "c.mp4")

        // 默认按 rank 顺序：先处理最早加入的库。
        let initialOwner = try await database.activeProcessingAssetID()
        XCTAssertEqual(initialOwner, aID)

        // 优先处理：最后的库跳到队首，下一个资产来自它。
        try await database.moveLibraryRootToFront(id: roots[2].id)
        let prioritizedOwner = try await database.activeProcessingAssetID()
        XCTAssertEqual(prioritizedOwner, cID)
    }

    func testPriorityChangeDoesNotPreemptRunningAsset() async throws {
        let temporary = try TemporaryDirectory()
        let (database, roots) = try await makeLibraryWithQueuedRoots(
            temporary.url.appending(path: "queue.sqlite"),
            rootNames: ["a", "b", "c"]
        )
        try await database.moveLibraryRootToFront(id: roots[1].id)
        let running = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(running.asset.relativePath, "b.mp4")

        // 队列再怎么变，运行中的资产持有全部车道直到排干。
        try await database.moveLibraryRootToFront(id: roots[0].id)
        let stickyOwner = try await database.activeProcessingAssetID()
        XCTAssertEqual(stickyOwner, running.asset.id)
        let blockedWhileSticky = try await database.claimNextIndexJob()
        XCTAssertEqual(blockedWhileSticky, .idle)

        try await database.returnIndexJobToQueue(
            claim: running.job.claimToken,
            stage: "test_release"
        )
        let next = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(next.asset.relativePath, "a.mp4")
    }

    func testCompletedLibraryReentersQueueAtItsRank() async throws {
        let temporary = try TemporaryDirectory()
        let (database, roots) = try await makeLibraryWithQueuedRoots(
            temporary.url.appending(path: "queue.sqlite"),
            rootNames: ["a", "b", "c"]
        )
        // c 优先到队首并完成处理；完成后它离开队列，rank 保留。
        try await database.moveLibraryRootToFront(id: roots[2].id)
        let cTarget = try unwrapTarget(try await database.claimNextIndexJob())
        XCTAssertEqual(cTarget.asset.relativePath, "c.mp4")
        try await database.commitIndexOutput(
            claim: cTarget.job.claimToken,
            segmentID: cTarget.segment.id,
            output: testIndexOutput(
                fingerprint: cTarget.asset.fingerprint,
                framePath: "Frames/c/00.jpg"
            ),
            inputVersion: "pipeline-v1"
        )

        let description = try unwrapTarget(try await database.claimNextDescribeJob())
        try await commitTestDescription(database: database, target: description)
        let statesAfterFinish = try await database.libraryRootQueueStates()
        XCTAssertEqual(statesAfterFinish[roots[2].id]?.pendingJobCount, 0)
        var ordered = LibraryRootQueue.orderedRoots(
            roots: try await database.libraryRoots(),
            states: statesAfterFinish
        )
        XCTAssertEqual(ordered.map(\.path).last, roots[2].path)

        // 重新产生任务（手动重跑等）时回到原队列位置：仍排在 a、b 之前。
        let cAssetID = try await assetID(database, relativePath: "c.mp4")
        try await database.requeueAssetIndexJobs(assetID: cAssetID)
        ordered = LibraryRootQueue.orderedRoots(
            roots: try await database.libraryRoots(),
            states: try await database.libraryRootQueueStates()
        )
        XCTAssertEqual(ordered.first?.path, roots[2].path)
        let cID = try await assetID(database, relativePath: "c.mp4")
        let reenteredOwner = try await database.activeProcessingAssetID()
        XCTAssertEqual(reenteredOwner, cID)
    }

    func testLibraryRootQueueStatesReflectSchedulableWork() async throws {
        let temporary = try TemporaryDirectory()
        let database = try MediaDatabase(url: temporary.url.appending(path: "queue.sqlite"))
        let root = try await database.addLibraryRoot(
            path: temporaryChildPath(temporary.url, name: "root-main"),
            bookmark: Data([1])
        )
        try await database.applyScan(
            rootID: root.id,
            result: MediaScanResult(
                assets: [
                    sampleAsset(
                        relativePath: "one.mp4",
                        durationMS: 10_000,
                        fingerprint: "one-fingerprint",
                        fileIdentifier: "one-file"
                    ),
                    sampleAsset(
                        relativePath: "two.mp4",
                        durationMS: 10_000,
                        fingerprint: "two-fingerprint",
                        fileIdentifier: "two-file"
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

        // 每个单段资产一个建库任务。
        var states = try await database.libraryRootQueueStates()
        XCTAssertEqual(states[root.id]?.pendingJobCount, 2)
        XCTAssertNotNil(states[root.id]?.lastJobActivityAt)
        XCTAssertFalse(states[root.id]?.isComplete ?? true)

        // 用户移除的媒体不再参与队列：任务随排除标记删除。
        let oneID = try await assetID(database, relativePath: "one.mp4")
        try await database.removeAsset(assetID: oneID)
        states = try await database.libraryRootQueueStates()
        XCTAssertEqual(states[root.id]?.pendingJobCount, 1)

        // 全部任务落定后视为完成；完成时刻即最后一次任务活动。
        let twoTarget = try unwrapTarget(try await database.claimNextIndexJob())
        try await database.commitIndexOutput(
            claim: twoTarget.job.claimToken,
            segmentID: twoTarget.segment.id,
            output: testIndexOutput(
                fingerprint: twoTarget.asset.fingerprint,
                framePath: "Frames/two/00.jpg"
            ),
            inputVersion: "pipeline-v1"
        )
        let description = try unwrapTarget(try await database.claimNextDescribeJob())
        try await commitTestDescription(database: database, target: description)
        states = try await database.libraryRootQueueStates()
        XCTAssertEqual(states[root.id]?.pendingJobCount, 0)
        XCTAssertNotNil(states[root.id]?.lastJobActivityAt)
        // applyScan 之后的记录才带 lastScanAt；扫描过的库无待处理任务即完成。
        let allRoots = try await database.libraryRoots()
        let scannedRoot = try XCTUnwrap(allRoots.first { $0.id == root.id })
        XCTAssertEqual(LibraryRootQueue.isProcessed(scannedRoot, states: states), true)
    }

    private func unwrapTarget(_ claim: JobClaim) throws -> SegmentIndexTarget {
        switch claim {
        case .target(let target):
            return target
        case .idle:
            return try XCTUnwrap(nil, "预期可认领任务，实际：\(claim)")
        }
    }

    private func commitTestDescription(
        database: MediaDatabase,
        target: SegmentIndexTarget,
        inputVersion: String = "v1",
        summary: String = "概要",
        modelID: String = "description-model",
        promptVersion: String = "prompt-v1",
        now: Date = Date()
    ) async throws {
        guard let revision = target.descriptionInputRevision else {
            XCTFail("描述任务缺少输入 revision")
            return
        }
        try await database.commitDescription(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            sourceFingerprint: target.asset.fingerprint,
            expectedInputRevision: revision,
            modelID: modelID,
            runtimeVersion: "test",
            promptVersion: promptVersion,
            inputVersion: inputVersion,
            description: SegmentDescription(
                summary: summary,
                visibleDetails: [],
                uncertainty: []
            ),
            now: now
        )
    }

    private func testIndexOutput(
        fingerprint: String,
        framePath: String,
        frameHash: UInt64 = 1,
        asrModelID: String = "asr-model",
        alignerModelID: String = "aligner-model",
        embeddingModelID: String = "embedding-model"
    ) -> SegmentIndexOutput {
        SegmentIndexOutput(
            sourceFingerprint: fingerprint,
            transcripts: [],
            ocr: [],
            frames: [
                SegmentFrameDraft(timeMS: 0, relativePath: framePath, perceptualHash: frameHash)
            ],
            embedding: EmbeddingVector(values: [0.6, 0.8], norm: 1),
            asrModelID: asrModelID,
            alignerModelID: alignerModelID,
            embeddingModelID: embeddingModelID,
            runtimeVersion: "test"
        )
    }

    private func migrationConfiguration(
        root: URL,
        asrModelID: String = "asr-model"
    ) -> ModelConfiguration {
        ModelConfiguration(
            schemaVersion: 1,
            omlx: .init(
                baseURL: URL(string: "http://127.0.0.1:8000/v1")!,
                asrModelID: asrModelID,
                descriptionModelID: "description-model"
            ),
            worker: .init(
                forcedAlignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                pythonLauncherPath: "/usr/bin/python3",
                modelRootPath: root.appending(path: "Models").path
            )
        )
    }

    private func endpointMigrationConfiguration() -> ModelConfiguration {
        ModelConfiguration(
            asr: ModelEndpoint(
                transport: .openAITranscription,
                endpointURL: URL(string: "https://replacement.example/v1/audio/transcriptions"),
                modelID: "asr-model"
            ),
            aligner: ModelEndpoint(
                transport: .mediaMemoryAlignment,
                endpointURL: URL(string: "https://replacement.example/alignment"),
                modelID: "aligner-model"
            ),
            embedding: ModelEndpoint(
                transport: .mediaMemoryEmbedding,
                endpointURL: URL(string: "https://replacement.example/embedding"),
                modelID: "embedding-model"
            ),
            description: ModelEndpoint(
                transport: .openAIChatCompletion,
                endpointURL: URL(string: "https://replacement.example/v1/chat/completions"),
                modelID: "description-model"
            ),
            localWorker: nil
        )
    }

    private func sampleAsset(
        relativePath: String,
        durationMS: Int64,
        fingerprint: String = "stable-fingerprint",
        fileIdentifier: String = "stable-file-id"
    ) -> ScannedMediaAsset {
        ScannedMediaAsset(
            relativePath: relativePath,
            standardizedPath: "/tmp/\(relativePath)",
            fileIdentifier: fileIdentifier,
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
}

private final class TemporaryDirectory {
    let url: URL

    init() throws {
        url = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-tests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }
}
