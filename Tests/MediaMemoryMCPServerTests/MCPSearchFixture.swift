import Foundation
@testable import MediaMemoryCore
@testable import MediaMemoryMCPServer

/// 端到端会话测试的数据底座：与 SearchServiceTests 的 SearchFixture 相同的
/// 提交路径（扫描 → 语义分片 → 建库任务 → 证据+向量原子提交），随后按生产拓扑打开
/// 只读连接供检索服务使用。
final class MCPSearchFixture: @unchecked Sendable {
    enum FixtureError: Error {
        case missingJob
    }

    let root: URL
    let databaseURL: URL
    let configuration: ModelConfiguration
    let segmentID: String
    let assetID: String
    let writer: MediaDatabase

    init() async throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "media-memory-mcp-tests-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        databaseURL = root.appending(path: "test.sqlite")
        writer = try MediaDatabase(url: databaseURL)
        configuration = ModelConfiguration(
            schemaVersion: 1,
            omlx: .init(
                baseURL: URL(string: "http://127.0.0.1:1/v1")!,
                asrModelID: "asr-model",
                descriptionModelID: "description-model"
            ),
            worker: .init(
                forcedAlignerModelID: "aligner-model",
                embeddingModelID: "embedding-model",
                pythonLauncherPath: "/usr/bin/python3",
                modelRootPath: root.appending(path: "missing-models").path
            )
        )
        let library = try await writer.addLibraryRoot(path: root.path, bookmark: Data([1]))
        try await writer.applyScan(
            rootID: library.id,
            result: MediaScanResult(
                assets: [
                    ScannedMediaAsset(
                        relativePath: "clip.mp4",
                        standardizedPath: root.appending(path: "clip.mp4").path,
                        fileIdentifier: "clip-file-id",
                        fileSize: 1_024,
                        modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                        durationMS: 40_000,
                        videoTrackCount: 1,
                        audioTrackCount: 1,
                        isPlayable: true,
                        fingerprint: "stable-fingerprint",
                        status: .ready,
                        errorMessage: nil
                    )
                ],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        _ = try await writer.reconcileSegmentationJobs(algorithmVersion: "mcp-test-segmentation")
        guard case .target(let segmentation) = try await writer.claimNextSegmentationJob() else {
            throw FixtureError.missingJob
        }
        try await writer.commitSegmentation(
            claim: segmentation.job.claimToken,
            assetID: segmentation.asset.id,
            sourceFingerprint: segmentation.asset.fingerprint,
            algorithmVersion: "mcp-test-segmentation",
            parametersJSON: "{}",
            segments: [.init(startMS: 0, endMS: 20_000), .init(startMS: 20_000, endMS: 40_000)]
        )
        let inputVersion = SegmentIndexer.inputVersion(for: configuration)
        try await writer.reconcileIndexJobs(
            embeddingModelID: configuration.embedding.derivationID,
            inputVersion: inputVersion
        )
        guard case .target(let target) = try await writer.claimNextIndexJob() else {
            throw FixtureError.missingJob
        }
        segmentID = target.segment.id
        assetID = target.asset.id
        try await Self.commitEvidence(target: target, database: writer, configuration: configuration)
    }

    private static func commitEvidence(
        target: SegmentIndexTarget,
        database: MediaDatabase,
        configuration: ModelConfiguration
    ) async throws {
        try await database.commitIndexOutput(
            claim: target.job.claimToken,
            segmentID: target.segment.id,
            output: SegmentIndexOutput(
                sourceFingerprint: target.asset.fingerprint,
                transcripts: [
                    TranscriptSentenceDraft(
                        text: "我们在京都车站讨论晚饭。",
                        language: "Chinese",
                        startMS: 100,
                        endMS: 2_000,
                        timingSource: "forced_alignment_sentence"
                    ),
                    TranscriptSentenceDraft(
                        text: "京都车站附近人很多。",
                        language: "Chinese",
                        startMS: 2_100,
                        endMS: 3_500,
                        timingSource: "forced_alignment_sentence"
                    )
                ],
                ocr: [
                    OCRObservationDraft(
                        text: "站牌写着京都车站",
                        confidence: 0.95,
                        boxX: 0.1,
                        boxY: 0.1,
                        boxWidth: 0.5,
                        boxHeight: 0.1,
                        startMS: 500,
                        endMS: 1_500
                    )
                ],
                frames: [],
                embedding: EmbeddingVector(values: [1, 0], norm: 1),
                asrModelID: configuration.asr.derivationID,
                alignerModelID: configuration.aligner.derivationID,
                embeddingModelID: configuration.embedding.derivationID,
                runtimeVersion: "test"
            ),
            inputVersion: SegmentIndexer.inputVersion(for: configuration)
        )
    }

    func recommitEvidence() async throws {
        try await writer.requeueSegmentIndexJob(segmentID: segmentID)
        guard case .target(let target) = try await writer.claimNextIndexJob(),
              target.segment.id == segmentID else { throw FixtureError.missingJob }
        try await Self.commitEvidence(target: target, database: writer, configuration: configuration)
    }

    func addSamePathInAnotherRoot() async throws -> MediaAssetRecord {
        let directory = root.appending(component: "another-library")
        let library = try await writer.addLibraryRoot(path: directory.path, bookmark: Data([2]))
        try await writer.applyScan(
            rootID: library.id,
            result: MediaScanResult(
                assets: [ScannedMediaAsset(
                    relativePath: "clip.mp4",
                    standardizedPath: directory.appending(component: "clip.mp4").path,
                    fileIdentifier: "other-clip-file-id",
                    fileSize: 2_048,
                    modificationDate: Date(timeIntervalSince1970: 1_700_000_001),
                    durationMS: 60_000,
                    videoTrackCount: 1,
                    audioTrackCount: 1,
                    isPlayable: true,
                    fingerprint: "other-fingerprint",
                    status: .ready,
                    errorMessage: nil
                )],
                unstableFileCount: 0,
                skippedFileCount: 0,
                errors: []
            )
        )
        guard let asset = try await writer.mediaAssets(rootID: library.id).first else {
            throw FixtureError.missingJob
        }
        return asset
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// 与生产一致的只读检索面。
    func makeBackend() async throws -> MediaMemorySearchBackend {
        let readOnly = try MediaDatabase(readOnlyURL: databaseURL)
        let search = SearchService(database: readOnly, configuration: configuration)
        return MediaMemorySearchBackend(
            searchService: search,
            database: readOnly,
            modelSummary: "test-summary"
        )
    }
}
