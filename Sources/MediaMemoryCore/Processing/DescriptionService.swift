import CryptoKit
import Foundation

public enum DescriptionServiceError: Error, LocalizedError, Sendable {
    case missingSegment
    case missingFrames

    public var errorDescription: String? {
        switch self {
        case .missingSegment:
            "片段已经不存在。"
        case .missingFrames:
            "片段代表帧缺失，请重试该建库任务。"
        }
    }
}

public actor DescriptionService {
    /// 每种媒体类型独立的描述 prompt 身份。v3/v2 起 JSON 形状改由提示词
    /// 约定（grammar 约束与 oMLX 原生 MTP 投机解码互斥），改版本会让对应
    /// 存量描述被判为旧版，等待手动刷新。
    public static let promptVersion = "observable-segment-description-v3"
    public static let imagePromptVersion = "observable-image-description-v2"

    public static func promptVersion(for kind: MediaKind) -> String {
        switch kind {
        case .video: promptVersion
        case .image: imagePromptVersion
        }
    }

    private let database: MediaDatabase
    private let configuration: ModelConfiguration
    private let runtime: LocalModelRuntime
    nonisolated let initialConcurrency: Int
    private let sourceCache: LocalSourceCache
    private let workRoot: URL

    public init(
        database: MediaDatabase,
        configuration: ModelConfiguration,
        runtime: LocalModelRuntime,
        sourceCache: LocalSourceCache,
        workRoot: URL
    ) {
        self.database = database
        self.configuration = configuration
        self.runtime = runtime
        initialConcurrency = runtime.initialDescriptionConcurrency
        self.sourceCache = sourceCache
        self.workRoot = workRoot.standardizedFileURL
    }

    func setConcurrency(_ value: Int) async {
        await runtime.setDescriptionConcurrency(value)
    }

    func canPrepareNextSource(after target: SegmentIndexTarget) async -> Bool {
        guard await runtime.shouldPrefetchSource(),
              let next = try? await database.nextSourceForPrefetch(after: target) else { return false }
        return await sourceCache.canPrepareNextSource(next)
    }

    public var descriptionModelID: String { configuration.description.derivationID }

    /// 展示用：最新缓存描述，不校验版本；调用方负责提示旧版。
    public func latestDescription(segmentID: String) async throws -> CachedSegmentDescription? {
        try await database.latestDescription(segmentID: segmentID)
    }

    public func latestDescriptions(assetID: String) async throws -> [String: CachedSegmentDescription] {
        try await database.latestDescriptions(assetID: assetID)
    }

    public func cachedDescription(segmentID: String) async throws -> CachedSegmentDescription? {
        guard let prepared = try? await prepareInput(segmentID: segmentID) else { return nil }
        return try await database.cachedDescription(
            segmentID: segmentID,
            inputVersion: prepared.inputVersion
        )
    }

    public func description(segmentID: String) async throws -> CachedSegmentDescription {
        let prepared = try await prepareInput(segmentID: segmentID)
        if let cached = try await database.cachedDescription(
            segmentID: segmentID,
            inputVersion: prepared.inputVersion
        ) {
            return cached
        }
        let value = try await generate(prepared).value
        try await database.saveDescription(
            segmentID: segmentID,
            sourceFingerprint: prepared.context.asset.fingerprint,
            expectedInputRevision: prepared.revision,
            modelID: configuration.description.derivationID,
            runtimeVersion: SegmentIndexer.runtimeVersion,
            promptVersion: Self.promptVersion(for: prepared.context.asset.mediaKind),
            inputVersion: prepared.inputVersion,
            description: value
        )
        guard let saved = try await database.cachedDescription(
            segmentID: segmentID,
            inputVersion: prepared.inputVersion
        ) else {
            throw DescriptionServiceError.missingSegment
        }
        return saved
    }

    /// 后台描述车道入口：描述写入与 job 完成在数据库中原子提交。
    public func description(
        for target: SegmentIndexTarget,
        onFramesReady: (@Sendable () async throws -> Void)? = nil
    ) async throws -> CachedSegmentDescription {
        guard let expectedRevision = target.descriptionInputRevision else {
            throw MediaDatabaseDerivationError.descriptionInputChanged
        }
        let prepared = try await prepareInput(
            segmentID: target.segment.id,
            expectedRevision: expectedRevision
        )
        if let cached = try await database.cachedDescription(
            segmentID: target.segment.id,
            inputVersion: prepared.inputVersion
        ) {
            try await database.completeDescribeJob(
                claim: target.job.claimToken,
                expectedInputRevision: prepared.revision
            )
            return cached
        }
        let value = try await generate(prepared, target: target, onFramesReady: onFramesReady)
        try Task.checkCancellation()
        try await PipelineTiming.measure("description_commit", id: target.segment.id) {
            try await database.commitVerifiedDescription(
                claim: target.job.claimToken,
                segmentID: target.segment.id,
                sourceFingerprint: prepared.context.asset.fingerprint,
                expectedInputRevision: prepared.revision,
                modelID: configuration.description.derivationID,
                runtimeVersion: SegmentIndexer.runtimeVersion,
                promptVersion: Self.promptVersion(for: prepared.context.asset.mediaKind),
                inputVersion: prepared.inputVersion,
                inference: value
            )
        }
        guard let saved = try await database.cachedDescription(
            segmentID: target.segment.id,
            inputVersion: prepared.inputVersion
        ) else {
            throw DescriptionServiceError.missingSegment
        }
        return saved
    }

    private struct PreparedDescriptionInput: Sendable {
        let context: SegmentSearchContext
        let frames: [SegmentFrameRecord]
        let revision: String
        let inputVersion: String
    }

    private func prepareInput(
        segmentID: String,
        expectedRevision: String? = nil
    ) async throws -> PreparedDescriptionInput {
        let (context, frames, revision) = try await database.descriptionInputs(
            segmentID: segmentID, expectedRevision: expectedRevision
        )
        return PreparedDescriptionInput(
            context: context,
            frames: frames,
            revision: revision,
            inputVersion: Self.inputVersion(
                context: context,
                frames: frames,
                modelID: configuration.description.derivationID
            )
        )
    }

    private func generate(
        _ input: PreparedDescriptionInput, target: SegmentIndexTarget? = nil,
        onFramesReady: (@Sendable () async throws -> Void)? = nil
    ) async throws -> VerifiedDescription {
        let kind = input.context.asset.mediaKind
        let directory = workRoot
            .appending(path: "DescriptionRuns", directoryHint: .isDirectory)
            .appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let timedImages: [TimedImageInput] = try await sourceCache.withMedia(for: input.context.asset) { [sourceCache] source in
            let mode = PipelineOptions.frames(for: kind)
            let staged = mode == .verify ? directory.appending(path: "verify") : directory
            let shared = mode != .off ? await sourceCache.takeFrames(
                input.frames, segmentID: input.context.segment.id, asset: input.context.asset, destination: staged
            ) : nil
            if let shared, mode == .reuse {
                PipelineTiming.mark("frames_reused", id: input.context.segment.id)
                return shared.map { TimedImageInput(timeMS: $0.timeMS, url: $0.imageURL) }
            }
            let original: [TimedImageInput] = try await PipelineTiming.measure("description_frames", id: input.context.segment.id) {
                switch kind {
                case .image:
                    let image = try await FrameExtractor.extractImageAsset(
                        assetURL: source.url, destinationDirectory: directory
                    )
                    return [TimedImageInput(timeMS: image.timeMS, url: image.imageURL)]
                case .video:
                    return try await FrameExtractor.descriptionImages(
                        input: source,
                        timesMS: input.frames.map(\.timeMS),
                        destinationDirectory: directory
                    )
                }
            }
            if let shared {
                let equal = shared.count == original.count && zip(shared, original).allSatisfy { previous, current in
                    previous.timeMS == current.timeMS && FileManager.default.contentsEqual(
                        atPath: previous.imageURL.path, andPath: current.url.path
                    )
                }
                PipelineTiming.mark(equal ? "frames_equal" : "frames_mismatch", id: input.context.segment.id)
            } else if mode != .off {
                PipelineTiming.mark("frames_fallback", id: input.context.segment.id)
            }
            return original
        }
        try Task.checkCancellation()
        // Only the private DescriptionRuns directory is needed from here on.
        // Never transfer ownership while the original is still leased.
        if let onFramesReady {
            try await onFramesReady()
        } else if let target, await runtime.shouldPrefetchSource(),
           let next = try? await database.nextSourceForPrefetch(after: target) {
            await sourceCache.stageNextSource(after: target.asset, next: next)
        }
        // 图片没有时间轴：证据不带时间区间标签。
        let evidenceText: String
        switch kind {
        case .image:
            evidenceText = input.context.evidence.map { evidence in
                let label = evidence.kind == .transcript ? "ASR" : "OCR"
                return "[\(label)] \(evidence.text)"
            }.joined(separator: "\n")
        case .video:
            evidenceText = input.context.evidence.map { evidence in
                let label = evidence.kind == .transcript ? "ASR" : "OCR"
                return "[\(label) \(Self.format(evidence.startMS))–\(Self.format(evidence.endMS))] \(evidence.text)"
            }.joined(separator: "\n")
        }
        let verify = target != nil && PipelineOptions.reuseGeneration
        let verifyLocal = target != nil && PipelineOptions.verifyLocalDescriptions
            && configuration.description.endpointURL?.isLoopbackHost == true
        let candidate = (verify || verifyLocal) ? try await database.descriptionReuseCandidate(
            segmentID: input.context.segment.id,
            fingerprint: input.context.asset.fingerprint,
            modelID: configuration.description.derivationID,
            promptVersion: Self.promptVersion(for: kind)
        ) : nil
        let result = try await PipelineTiming.measure("description_model", id: input.context.segment.id) {
            try await runtime.verifiedDescription(
                kind: kind,
                images: timedImages,
                evidenceText: evidenceText.isEmpty
                    ? (kind == .image ? "没有识别到 OCR 文本。" : "没有识别到 ASR 或 OCR 文本。")
                    : evidenceText,
                candidate: candidate, verify: verify, verifyLocal: verifyLocal
            )
        }
        if result.reusedRunID != nil { PipelineTiming.mark("description_reused", id: input.context.segment.id) }
        return result
    }

    static func inputVersion(
        context: SegmentSearchContext,
        frames: [SegmentFrameRecord],
        modelID: String
    ) -> String {
        let source = [
            Self.promptVersion(for: context.asset.mediaKind),
            modelID,
            context.asset.fingerprint,
            frames.map { "\($0.timeMS):\($0.relativePath):\($0.perceptualHash)" }.joined(separator: "|"),
            context.evidence.map { "\($0.id):\($0.text)" }.joined(separator: "|")
        ].joined(separator: "\n")
        return SHA256.hash(data: Data(source.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private nonisolated static func format(_ milliseconds: Int64) -> String {
        String(format: "%.3fs", Double(milliseconds) / 1_000)
    }
}
