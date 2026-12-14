import CryptoKit
import Foundation

public enum LocalSourceCacheError: Error, LocalizedError, Sendable {
    case insufficientSpace(required: Int64, available: Int64)
    case sourceTooLarge(size: Int64, limit: Int64)
    case sourceChanged
    case invalidCachedCopy
    case cacheInUse

    public var errorDescription: String? {
        switch self {
        case let .insufficientSpace(required, available):
            "本地空间不足，缓存视频至少需要 \(Self.bytes(required))，当前可用 \(Self.bytes(available))。"
        case let .sourceTooLarge(size, limit):
            "视频大小为 \(Self.bytes(size))，超过本地缓存上限 \(Self.bytes(limit))。"
        case .sourceChanged:
            "源视频在缓存期间发生变化。"
        case .invalidCachedCopy:
            "本地视频缓存校验失败。"
        case .cacheInUse:
            "当前视频仍在处理中，暂时不能切换本地缓存。"
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .file)
    }
}

/// Owns one source at a time. Verified ranges and complete snapshots share
/// the same queue slot, cancellation, lease and cleanup rules.
///
/// The cache is shared by segmentation, evidence extraction, and description.
/// Queue ownership is released only after all jobs finish. Once the last
/// description has its own images, the single slot can stage the next source.
public actor LocalSourceCache {
    public typealias AvailableCapacity = @Sendable (URL) throws -> Int64
    public typealias AuthorizeSource = @Sendable (MediaAssetRecord) async throws -> Void

    public static let defaultMinimumFreeBytes: Int64 = 10 * 1_024 * 1_024 * 1_024
    public static let defaultMaximumSourceBytes: Int64 = 100 * 1_024 * 1_024 * 1_024

    private struct Entry {
        let assetID: String
        let fingerprint: String
        let url: URL
        let fileSize: Int64
        let contentFingerprint: String
        let fullSHA256: String?
        var ranges: RangeMediaSource?
    }

    private struct FullCopyDigest: Equatable, Sendable {
        let byteCount: Int64
        let sha256: String
    }

    private let root: URL
    private let minimumFreeBytes: Int64
    private let maximumSourceBytes: Int64
    private let availableCapacity: AvailableCapacity
    private let authorizeSource: AuthorizeSource
    private let operationGate = AsyncOperationGate()
    // Only the last serial description of a source uses this gate. The next
    // source may decode one segment, but cannot start a second model workload.
    nonisolated let serialDescription = AsyncOperationGate()
    private var entry: Entry?
    private var exportHints = [String: ExportReadHint]()
    private let rangeReads: Bool?

    func acceptExport(_ hints: [String: ExportReadHint]) {
        // One bounded, process-local batch. No persistent links to camera media.
        exportHints = hints
    }

    private var stagingTask: Task<Void, Never>?
    private var stagingOwner: String?
    private var staged = false
    private var audioTransfer: (url: URL, endMS: Int64, digest: SHA256.Digest)?
    private var frameTransfer: FrameTransfer?
    private var activeLeaseCount = 0
    private var leaseWaiters: [CheckedContinuation<Void, Never>] = []

    public init(
        workRoot: URL,
        minimumFreeBytes: Int64 = LocalSourceCache.defaultMinimumFreeBytes,
        maximumSourceBytes: Int64 = LocalSourceCache.defaultMaximumSourceBytes,
        availableCapacity: AvailableCapacity? = nil,
        rangeReads: Bool? = nil,
        authorizeSource: @escaping AuthorizeSource = { _ in }
    ) {
        root = workRoot.standardizedFileURL
            .appending(path: "SourceCache", directoryHint: .isDirectory)
        self.minimumFreeBytes = max(0, minimumFreeBytes)
        self.maximumSourceBytes = max(1, maximumSourceBytes)
        self.availableCapacity = availableCapacity ?? LocalSourceCache.volumeAvailableCapacity
        self.authorizeSource = authorizeSource
        self.rangeReads = rangeReads ?? ProcessInfo.processInfo.environment["MEDIA_MEMORY_RANGE_READS"].map { $0 == "1" }
    }

    public func localURL(for asset: MediaAssetRecord) async throws -> URL {
        try await withLocalURL(for: asset) { $0 }
    }

    func workingURL(for asset: MediaAssetRecord) async throws -> URL {
        if activeLeaseCount > 0, let entry {
            guard entry.assetID == asset.id,
                  entry.fingerprint == asset.fingerprint else {
                throw LocalSourceCacheError.cacheInUse
            }
            try validate(entry)
            return entry.url
        }
        try await operationGate.acquire()
        do {
            let url = try await materializeLocalURL(for: asset)
            await operationGate.release()
            return url
        } catch {
            await operationGate.release()
            throw error
        }
    }

    /// Keeps the cached file alive until the supplied operation has actually
    /// returned. This remains true when an outer timeout stops waiting for a
    /// non-cooperative AVFoundation task.
    public func withLocalURL<Value: Sendable>(
        for asset: MediaAssetRecord,
        operation: @escaping @Sendable (URL) async throws -> Value
    ) async throws -> Value {
        try await withMedia(for: asset) { input in
            try await input.ranges?.complete()
            return try await operation(input.url)
        }
    }

    func withMedia<Value: Sendable>(
        for asset: MediaAssetRecord,
        operation: @escaping @Sendable (MediaInput) async throws -> Value
    ) async throws -> Value {
        // A timed-out AVFoundation task may keep an outer lease while a nested
        // operation asks for the same source. Reuse it directly instead of
        // waiting behind a remover that is itself waiting for that lease.
        if activeLeaseCount > 0, let entry {
            guard entry.assetID == asset.id,
                  entry.fingerprint == asset.fingerprint else {
                throw LocalSourceCacheError.cacheInUse
            }
            try validate(entry)
            activeLeaseCount += 1
            return try await runLeased(url: entry.url, operation: operation)
        }

        try await operationGate.acquire()
        let url: URL
        do {
            url = try await materializeLocalURL(for: asset)
            activeLeaseCount += 1
            await operationGate.release()
        } catch {
            await operationGate.release()
            throw error
        }

        return try await runLeased(url: url, operation: operation)
    }

    private func runLeased<Value: Sendable>(
        url: URL,
        operation: @escaping @Sendable (MediaInput) async throws -> Value
    ) async throws -> Value {
        do {
            let value = try await operation(MediaInput(url: url, ranges: entry?.ranges))
            releaseLease()
            return value
        } catch {
            releaseLease()
            throw error
        }
    }

    /// 不在这里切换任务所有权。预读失败留给真正认领后的普通路径分类及重试。
    func stageNextSource(after current: MediaAssetRecord, next: MediaAssetRecord) {
        guard stagingTask == nil, !staged, stagingOwner == nil,
              current.id != next.id, current.rootID == next.rootID,
              entry?.assetID == current.id, entry?.fingerprint == current.fingerprint,
              activeLeaseCount == 0, !Task.isCancelled else { return }
        stagingTask = Task(priority: .utility) {
            await stageIfIdle(current: current, next: next)
            stagingTask = nil
        }
    }

    private func stageIfIdle(current: MediaAssetRecord, next: MediaAssetRecord) async {
        do { try await operationGate.acquire() } catch { return }
        if !Task.isCancelled, entry?.assetID == current.id,
           entry?.fingerprint == current.fingerprint, activeLeaseCount == 0 {
            stagingOwner = current.id
            do {
                _ = try await PipelineTiming.measure("source_prefetch", id: next.id) {
                    try await materializeLocalURL(for: next, prefetch: true)
                }
                staged = true
            } catch {
                // 仅隐藏预读。原任务的完成、失败和暂停仍由正常流程处理。
            }
        }
        await operationGate.release()
    }

    func waitForStaging() async { await stagingTask?.value }

    func cancelStaging() async {
        stagingTask?.cancel()
        await waitForStaging()
    }

    private func materializeLocalURL(for asset: MediaAssetRecord, prefetch: Bool = false) async throws -> URL {
        // 预读之后可能发生重排、撤权或换片。按真实认领重新授权并核对源。
        if staged {
            staged = false
            if let entry, entry.assetID == asset.id, entry.fingerprint == asset.fingerprint {
                do {
                    try await authorizeSource(asset)
                    try Task.checkCancellation()
                    let url = URL(fileURLWithPath: asset.standardizedPath).standardizedFileURL
                    let snapshot = try FileFingerprint.snapshot(for: url)
                    let fingerprints = try FileFingerprint.fingerprints(for: url, snapshot: snapshot)
                    guard fingerprints.light == asset.fingerprint, fingerprints.content == entry.contentFingerprint
                    else { throw LocalSourceCacheError.sourceChanged }
                } catch {
                    try removeAllFiles()
                    self.entry = nil
                    try Task.checkCancellation()
                }
            }
        }
        if !prefetch { stagingOwner = nil }
        if let entry,
           entry.assetID == asset.id,
           entry.fingerprint == asset.fingerprint {
            do {
                try validate(entry)
                return entry.url
            } catch {
                guard activeLeaseCount == 0 else {
                    throw LocalSourceCacheError.cacheInUse
                }
                try removeAllFiles()
                self.entry = nil
                // An in-flight change must not silently start a different
                // version under the same lightweight library fingerprint.
                if entry.ranges != nil { throw error }
            }
        }

        try Task.checkCancellation()
        guard activeLeaseCount == 0 else {
            throw LocalSourceCacheError.cacheInUse
        }
        try removeAllFiles()
        entry = nil
        // 源访问段（授权、源读取与复制）统一归一化：除取消与本地缓存自身的
        // 已知错误外，任何失败都按“整个源暂时不可访问”上报，由应用层决定
        // 停车；单视频自身问题（内容变化、缓存校验、本地容量）不在此列。
        do {
            let url = try await copySourceThroughCache(asset)
            return url
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as LocalSourceCacheError {
            throw error
        } catch let error as SourceUnavailableError {
            throw error
        } catch {
            throw SourceUnavailableError(rootID: asset.rootID, underlying: error)
        }
    }

    /// 从源复制并校验；失败由调用方在源缓存边界归一化为源不可用。
    private func copySourceThroughCache(_ asset: MediaAssetRecord) async throws -> URL {
        // Resolving a security-scoped bookmark may wake an offline NAS. Do it
        // only when a processing lane actually needs to materialize this source.
        try await authorizeSource(asset)
        try Task.checkCancellation()
        let sourceURL = URL(fileURLWithPath: asset.standardizedPath).standardizedFileURL
        let initialVersion = try? SourceVersion(sourceURL)
        let before = try FileFingerprint.snapshot(for: sourceURL)
        let (beforeFingerprint, sourceContentFingerprint) = try FileFingerprint.fingerprints(
            for: sourceURL, snapshot: before
        )
        guard beforeFingerprint == asset.fingerprint else {
            throw LocalSourceCacheError.sourceChanged
        }

        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let available = try availableCapacity(root)
        let (sum, overflow) = before.fileSize.addingReportingOverflow(minimumFreeBytes)
        let required = overflow ? Int64.max : sum
        guard available >= required else {
            throw LocalSourceCacheError.insufficientSpace(required: required, available: available)
        }
        let proportionalLimit = max(1, available / 4)
        let effectiveLimit = min(maximumSourceBytes, proportionalLimit)
        guard before.fileSize <= effectiveLimit else {
            throw LocalSourceCacheError.sourceTooLarge(
                size: before.fileSize,
                limit: effectiveLimit
            )
        }

        let key = SHA256.hash(data: Data(asset.id.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let partialDirectory = root.appending(
            path: ".partial-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let finalDirectory = root.appending(path: key, directoryHint: .isDirectory)
        let extensionValue = sourceURL.pathExtension
        let filename = extensionValue.isEmpty ? "source" : "source.\(extensionValue)"
        let partialURL = partialDirectory.appending(path: filename)
        let finalURL = finalDirectory.appending(path: filename)

        let exported = exportHints.removeValue(forKey: sourceURL.path)
        let hint = exported?.destination == initialVersion ? exported : nil
        // Keep the full-copy space reserve even for sparse media, so the
        // decoder can always fall back without allocating another snapshot.
        if asset.mediaKind == .video, asset.videoTrackCount == 1,
           sourceURL.pathExtension.lowercased() == "mp4",
           RangeMediaSource.eligibleSizes.contains(before.fileSize),
           let version = initialVersion, version.size == before.fileSize,
           rangeReads ?? (hint?.blocks.isEmpty == false ||
               (try? sourceURL.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false) {
            try FileManager.default.createDirectory(at: finalDirectory, withIntermediateDirectories: true)
            do {
                let ranges = try RangeMediaSource(url: sourceURL, version: version, cache: finalURL,
                                                  rootID: asset.rootID, hint: hint)
                let supported = try? await AsyncTimeout.run(for: .seconds(15), operationName: "检查视频轨道") {
                    try await ranges.supportsRangeDecoding()
                }
                try Task.checkCancellation()
                try ranges.validate()
                if supported != true {
                    try await ranges.complete()
                    PipelineTiming.mark("range_full_fallback", id: asset.id)
                }
                try ranges.validate()
                entry = Entry(assetID: asset.id, fingerprint: asset.fingerprint, url: finalURL,
                              fileSize: before.fileSize, contentFingerprint: sourceContentFingerprint,
                              fullSHA256: nil, ranges: ranges)
                PipelineTiming.mark("source_ranges", id: asset.id)
                return finalURL
            } catch {
                try FileManager.default.removeItem(at: finalDirectory)
                try Task.checkCancellation()
                throw error
            }
        }

        try FileManager.default.createDirectory(
            at: partialDirectory,
            withIntermediateDirectories: true
        )
        do {
            let copiedDigest = try await PipelineTiming.measure("source_copy", id: asset.id) {
                if let hint {
                    // Photos and formats requiring a complete local URL. A
                    // missing card or a different SHA must fall back to the NAS.
                    if let local = try? await Self.copyFile(from: hint.original, to: partialURL, hint: hint),
                       local.sha256 == hint.sha256, local.byteCount == before.fileSize,
                       try SourceVersion(sourceURL) == hint.destination {
                        PipelineTiming.mark("source_from_export", id: asset.id)
                        return local
                    }
                    try Task.checkCancellation()
                    if FileManager.default.fileExists(atPath: partialURL.path) {
                        try FileManager.default.removeItem(at: partialURL)
                    }
                }
                return try await Self.copyFile(from: sourceURL, to: partialURL)
            }
            let after = try FileFingerprint.snapshot(for: sourceURL)
            let afterFingerprint = try FileFingerprint.lightFingerprint(for: sourceURL, snapshot: after)
            guard after == before, afterFingerprint == asset.fingerprint,
                  try hint == nil || SourceVersion(sourceURL) == hint?.destination else {
                throw LocalSourceCacheError.sourceChanged
            }

            let cachedSnapshot = try FileFingerprint.snapshot(for: partialURL)
            let cachedContentFingerprint = try FileFingerprint.sampledContentFingerprint(
                for: partialURL,
                snapshot: cachedSnapshot
            )
            let cachedDigest = try await PipelineTiming.measure("copy_verify", id: asset.id) {
                try await Self.fullDigest(of: partialURL)
            }
            guard cachedSnapshot.fileSize == before.fileSize,
                  cachedContentFingerprint == sourceContentFingerprint,
                  cachedDigest == copiedDigest else {
                throw LocalSourceCacheError.invalidCachedCopy
            }

            try? FileManager.default.removeItem(at: finalDirectory)
            try FileManager.default.moveItem(at: partialDirectory, to: finalDirectory)
            entry = Entry(
                assetID: asset.id,
                fingerprint: asset.fingerprint,
                url: finalURL,
                fileSize: before.fileSize,
                contentFingerprint: sourceContentFingerprint,
                fullSHA256: cachedDigest.sha256
            )
            return finalURL
        } catch {
            try? FileManager.default.removeItem(at: partialDirectory)
            throw error
        }
    }

    public func cachedAssetID() -> String? {
        if let stagingOwner { return stagingOwner }
        if staged { return nil }
        guard let entry, FileManager.default.fileExists(atPath: entry.url.path) else {
            self.entry = nil
            return nil
        }
        return entry.assetID
    }

    func canPrepareNextSource(_ next: MediaAssetRecord) -> Bool {
        guard let available = try? availableCapacity(root),
              next.fileSize > 0, next.fileSize <= maximumSourceBytes,
              next.fileSize <= available / 4 else { return false }
        // Leave room for decoded inputs in addition to the source reserve.
        return available - next.fileSize - minimumFreeBytes >= 64 * 1_024 * 1_024
    }

    /// 仅在同一份已经过全量回读校验的原片上生成可复用的派生证明。
    func verifiedDigest(for asset: MediaAssetRecord, url: URL) -> String? {
        guard let entry, entry.url == url, entry.assetID == asset.id,
              entry.fingerprint == asset.fingerprint else { return nil }
        return entry.fullSHA256
    }

    public func validateLocalURL(_ url: URL, for asset: MediaAssetRecord) throws {
        guard let entry,
              entry.assetID == asset.id,
              entry.fingerprint == asset.fingerprint,
              entry.url == url else {
            throw LocalSourceCacheError.invalidCachedCopy
        }
        try validate(entry)
    }

    public func remove(assetID: String) async throws {
        _ = try await removeIfUnused(assetID: assetID) { true }
    }

    public func removeIfUnused(
        assetID: String,
        canRemove: @escaping @Sendable () async throws -> Bool
    ) async throws -> Bool {
        try await operationGate.acquire()
        do {
            guard (stagingOwner ?? entry?.assetID) == assetID else {
                await operationGate.release()
                return false
            }
            guard try await canRemove() else {
                await operationGate.release()
                return false
            }
            await waitForLeases()
            guard try await canRemove() else {
                await operationGate.release()
                return false
            }
            if !staged || entry?.assetID == assetID {
                try removeAllFiles()
                entry = nil
                staged = false
            }
            stagingOwner = nil
            await operationGate.release()
            return true
        } catch {
            await operationGate.release()
            throw error
        }
    }

    public func removeAll() async throws {
        try await removeAll(whileIdle: { true })
    }

    /// Waiting for an AVFoundation lease may outlive a pause. Do not evict
    /// the source of a newly resumed queue.
    public func removeAll(whileIdle idle: @escaping @Sendable () async -> Bool) async throws {
        guard await idle() else { return }
        stagingTask?.cancel()
        try await operationGate.acquire()
        do {
            await waitForLeases()
            guard await idle() else {
                await operationGate.release()
                return
            }
            try removeAllFiles()
            entry = nil
            staged = false
            stagingOwner = nil
            await operationGate.release()
        } catch {
            await operationGate.release()
            throw error
        }
    }

    public static func cleanupAbandoned(in workRoot: URL) throws {
        let root = workRoot.standardizedFileURL
            .appending(path: "SourceCache", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.removeItem(at: root)
    }

    /// 只有一个待交接片段。源副本目录拥有硬链接，交接后由描述任务独占。
    /// 跨卷或空间不足等任何问题都退回原始取帧路径。
    private struct FrameTransfer {
        let directory: URL
        let segmentID: String
        let frames: [SegmentFrameDraft]
        let digests: [SHA256.Digest]
    }

    func offerFrames(
        _ images: [FrameSample], stored: [SegmentFrameDraft],
        segmentID: String, asset: MediaAssetRecord
    ) {
        guard let entry, entry.assetID == asset.id, entry.fingerprint == asset.fingerprint,
              !images.isEmpty, images.count == stored.count,
              zip(images, stored).allSatisfy({ image, frame in
                  image.matchesRequest && image.timeMS == frame.timeMS && image.perceptualHash == frame.perceptualHash
              }) else { return }
        let files = FileManager.default
        if let old = frameTransfer { try? files.removeItem(at: old.directory) }
        frameTransfer = nil
        let directory = entry.url.deletingLastPathComponent().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false)
            var digests = [SHA256.Digest]()
            for (index, image) in images.enumerated() {
                let url = directory.appending(path: "\(index).jpg")
                try files.linkItem(at: image.imageURL, to: url)
                digests.append(SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe)))
            }
            frameTransfer = .init(directory: directory, segmentID: segmentID, frames: stored, digests: digests)
        } catch {
            try? files.removeItem(at: directory)
        }
    }

    func takeFrames(
        _ frames: [SegmentFrameRecord], segmentID: String, asset: MediaAssetRecord, destination: URL
    ) -> [FrameSample]? {
        guard let transfer = frameTransfer, transfer.segmentID == segmentID,
              entry?.assetID == asset.id, entry?.fingerprint == asset.fingerprint else { return nil }
        frameTransfer = nil
        let files = FileManager.default
        defer { try? files.removeItem(at: transfer.directory) }
        guard transfer.frames.count == frames.count else { return nil }
        for (index, frame) in frames.enumerated() {
            let draft = transfer.frames[index]
            guard frame.segmentID == segmentID, frame.ordinal == index,
                  draft.timeMS == frame.timeMS, draft.relativePath == frame.relativePath,
                  draft.perceptualHash == frame.perceptualHash,
                  let data = try? Data(contentsOf: transfer.directory.appending(path: "\(index).jpg"), options: .mappedIfSafe),
                  SHA256.hash(data: data) == transfer.digests[index] else { return nil }
        }
        do {
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try files.moveItem(at: transfer.directory, to: destination)
            return frames.enumerated().map { index, frame in
                FrameSample(timeMS: frame.timeMS, imageURL: destination.appending(path: "\(index).jpg"),
                            perceptualHash: frame.perceptualHash)
            }
        } catch { return nil }
    }

    func offerAudio(_ url: URL, for asset: MediaAssetRecord, endMS: Int64) {
        guard let entry, entry.assetID == asset.id, entry.fingerprint == asset.fingerprint,
              url.deletingLastPathComponent() == entry.url.deletingLastPathComponent(),
              let bytes = try? Data(contentsOf: url), bytes.count > 44 else { return }
        if let old = audioTransfer { try? FileManager.default.removeItem(at: old.url) }
        audioTransfer = (url, endMS, SHA256.hash(data: bytes))
    }

    func takeAudio(for target: SegmentIndexTarget, destination: URL) -> Bool {
        guard let audio = audioTransfer, entry?.assetID == target.asset.id,
              entry?.fingerprint == target.asset.fingerprint, target.segment.startMS == 0,
              target.segment.endMS == audio.endMS, target.asset.durationMS == audio.endMS else { return false }
        audioTransfer = nil
        defer { try? FileManager.default.removeItem(at: audio.url) }
        do {
            guard try SHA256.hash(data: Data(contentsOf: audio.url)) == audio.digest else { return false }
            try FileManager.default.moveItem(at: audio.url, to: destination)
            return true
        } catch { return false }
    }

    private func removeAllFiles() throws {
        if let ranges = entry?.ranges {
            ranges.stop()
            if PipelineTiming.enabled, let entry {
                let reads = ranges.reads
                PipelineTiming.mark("range_source_\(reads.source)_original_\(reads.original)", id: entry.assetID)
            }
        }
        audioTransfer = nil
        frameTransfer = nil
        guard FileManager.default.fileExists(atPath: root.path) else { return }
        try FileManager.default.removeItem(at: root)
    }

    private func validate(_ entry: Entry) throws {
        if let ranges = entry.ranges { return try ranges.validate() }
        let snapshot = try FileFingerprint.snapshot(for: entry.url)
        let fingerprint = try FileFingerprint.sampledContentFingerprint(
            for: entry.url,
            snapshot: snapshot
        )
        guard snapshot.fileSize == entry.fileSize,
              fingerprint == entry.contentFingerprint else {
            throw LocalSourceCacheError.invalidCachedCopy
        }
    }

    private func waitForLeases() async {
        guard activeLeaseCount > 0 else { return }
        await withCheckedContinuation { continuation in
            leaseWaiters.append(continuation)
        }
    }

    private func releaseLease() {
        activeLeaseCount = max(0, activeLeaseCount - 1)
        guard activeLeaseCount == 0 else { return }
        if PipelineTiming.enabled, let entry { PipelineTiming.mark("source_idle", id: entry.assetID) }
        let waiters = leaseWaiters
        leaseWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private nonisolated static func volumeAvailableCapacity(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey
        ])
        if let value = values.volumeAvailableCapacityForImportantUsage {
            return max(0, value)
        }
        if let value = values.volumeAvailableCapacity {
            return max(0, Int64(value))
        }
        let attributes = try FileManager.default.attributesOfFileSystem(
            forPath: url.path
        )
        if let value = attributes[.systemFreeSize] as? NSNumber {
            return max(0, value.int64Value)
        }
        return 0
    }

    private nonisolated static func copyFile(
        from source: URL,
        to destination: URL,
        hint: ExportReadHint? = nil
    ) async throws -> FullCopyDigest {
        let task = Task.detached(priority: .utility) {
            FileManager.default.createFile(atPath: destination.path, contents: nil)
            let input = try hint?.openOriginal() ?? FileHandle(forReadingFrom: source)
            let output = try FileHandle(forWritingTo: destination)
            var hasher = SHA256()
            var byteCount: Int64 = 0
            defer {
                try? input.close()
                try? output.close()
            }
            while true {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: 4 * 1_024 * 1_024),
                      !chunk.isEmpty else { break }
                hasher.update(data: chunk)
                byteCount += Int64(chunk.count)
                if let hint, byteCount > hint.destination.size { throw LocalSourceCacheError.sourceChanged }
                try output.write(contentsOf: chunk)
            }
            try output.synchronize()
            return FullCopyDigest(
                byteCount: byteCount,
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined()
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private nonisolated static func fullDigest(of url: URL) async throws -> FullCopyDigest {
        let task = Task.detached(priority: .utility) {
            let input = try FileHandle(forReadingFrom: url)
            var hasher = SHA256()
            var byteCount: Int64 = 0
            defer { try? input.close() }
            while true {
                try Task.checkCancellation()
                guard let chunk = try input.read(upToCount: 4 * 1_024 * 1_024),
                      !chunk.isEmpty else { break }
                hasher.update(data: chunk)
                byteCount += Int64(chunk.count)
            }
            return FullCopyDigest(
                byteCount: byteCount,
                sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined()
            )
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
