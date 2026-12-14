@preconcurrency import AVFoundation
import CryptoKit
import Darwin
import Foundation

/// Compare both the open file and its name. In particular a same-size rewrite
/// with a restored mtime still changes ctime. Never follow a replacement symlink.
struct SourceVersion: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    let modified: [Int]
    let changed: [Int]

    init(_ url: URL, descriptor: Int32? = nil) throws {
        var info = stat()
        let status = descriptor.map { fstat($0, &info) } ?? lstat(url.path, &info)
        guard status == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_ino != 0 else {
            throw LocalSourceCacheError.sourceChanged
        }
        device = info.st_dev
        inode = info.st_ino
        size = info.st_size
        modified = [info.st_mtimespec.tv_sec, info.st_mtimespec.tv_nsec]
        changed = [info.st_ctimespec.tv_sec, info.st_ctimespec.tv_nsec]
    }

    static func openFile(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }
}

/// Only created from a successful in-process export. No path or checksum is
/// trusted from a user-editable selection.json. No original bytes are kept.
struct ExportReadHint: Sendable {
    let original: URL
    let originalVersion: SourceVersion
    let destination: SourceVersion
    let sha256: String
    let blocks: [SHA256.Digest]

    func openOriginal() throws -> FileHandle {
        let file = try SourceVersion.openFile(original)
        let current = try SourceVersion(original, descriptor: file.fileDescriptor)
        guard current.device == originalVersion.device, current.inode == originalVersion.inode,
              current.size == destination.size else { throw LocalSourceCacheError.sourceChanged }
        return file
    }
}

/// A decoding operation must use makeAsset(), never pass a sparse file to a
/// file URL consumer. The local URL also identifies the lease and scratch root.
struct MediaInput: Sendable {
    let url: URL
    var ranges: RangeMediaSource?

    func makeAsset() -> AVURLAsset {
        ranges?.makeAsset() ?? AVURLAsset(url: url)
    }

    /// Retry a decoder that cannot use a custom URL on a verified regular file.
    /// Source changes, IO failures and cancellation are never decoder fallbacks.
    func decode<T: Sendable>(_ body: @Sendable (MediaInput) async throws -> T) async throws -> T {
        guard let ranges else { return try await body(self) }
        if ranges.isComplete {
            try ranges.validate()
            let result = try await body(MediaInput(url: url))
            try ranges.validate()
            return result
        }
        do {
            let result = try await body(self)
            try Task.checkCancellation()
            try ranges.validate()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            try ranges.validate()
            try await ranges.complete()
            let result = try await body(MediaInput(url: url))
            try ranges.validate()
            return result
        }
    }
}

/// One serial queue owns the file cursors, block hashes and AVFoundation
/// callbacks. Each callback responds with at most one block before yielding,
/// so a seek can cancel read-ahead without draining the rest of the movie.
final class RangeMediaSource: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let blockSize = 64 * 1024
    static let eligibleSizes: ClosedRange<Int64> = 4_194_304...4_294_967_296
    static let exportBlockLimit = 262_144
    private let queue = DispatchQueue(label: "MediaMemory.video-ranges", qos: .utility)
    private let source: FileHandle
    private let scratch: FileHandle
    private let url: URL
    private let version: SourceVersion
    private let rootID: String
    private let hint: ExportReadHint?
    private var alternate: FileHandle?
    private var hashes = [Int: SHA256.Digest]()
    private var failure: Error?
    private let cacheURL: URL
    private var completeVersion: SourceVersion?
    private var stopped = false
    private var remoteBytes: Int64 = 0
    private var originalBytes: Int64 = 0

    var isComplete: Bool { queue.sync { completeVersion != nil } }

    var reads: (source: Int64, original: Int64) { queue.sync { (remoteBytes, originalBytes) } }

    init(url: URL, version: SourceVersion, cache: URL, rootID: String, hint: ExportReadHint?) throws {
        self.url = url
        cacheURL = cache
        self.rootID = rootID
        source = try SourceVersion.openFile(url)
        // Some SMB servers report the server ctime before open and the mtime
        // in its place while a read handle exists. Pin the opened version and
        // compare like-for-like thereafter. Never waive an identity change.
        let opened = try SourceVersion(url, descriptor: source.fileDescriptor)
        guard opened.device == version.device, opened.inode == version.inode,
              opened.modified == version.modified, opened.size == version.size,
              opened.changed == version.changed ||
                (opened.changed == opened.modified &&
                    (try? url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == false)
        else { throw LocalSourceCacheError.sourceChanged }
        self.version = opened
        self.hint = hint?.destination == version ? hint : nil
        if let hint = self.hint, !hint.blocks.isEmpty { alternate = try? hint.openOriginal() }
        let fd = open(cache.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LocalSourceCacheError.invalidCachedCopy }
        scratch = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        super.init()
    }

    func makeAsset() -> AVURLAsset {
        let asset = AVURLAsset(url: URL(string: "mm-source://local/\(UUID().uuidString).mp4")!)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /// Compressed audio can yield different sample counts even across two
    /// AVAssetReader runs on the same file. Restrict the new path to the
    /// verified camera profile, before *any* analysis uses the custom URL.
    func supportsRangeDecoding() async throws -> Bool {
        let asset = makeAsset()
        let video = try await asset.loadTracks(withMediaType: .video)
        guard video.count == 1 else { return false }
        let formats = try await video[0].load(.formatDescriptions)
        guard !formats.isEmpty, formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kCMVideoCodecType_HEVC }) else {
            return false
        }
        let audio = try await asset.loadTracks(withMediaType: .audio)
        guard audio.count <= 1 else { return false }
        if let track = audio.first {
            let formats = try await track.load(.formatDescriptions)
            guard !formats.isEmpty, formats.allSatisfy({ CMFormatDescriptionGetMediaSubType($0) == kAudioFormatLinearPCM })
                else { return false }
        }
        return true
    }

    func stop() {
        queue.sync {
            stopped = true
            try? source.close()
            try? alternate?.close()
            try? scratch.close()
        }
    }

    func validate() throws {
        try queue.sync { try checkVersion() }
    }

    private func checkVersion() throws {
        if let failure { throw failure }
        guard !stopped else { throw CancellationError() }
        if let completeVersion, (try? SourceVersion(cacheURL)) != completeVersion {
            throw LocalSourceCacheError.invalidCachedCopy
        }
        do {
            guard try SourceVersion(url, descriptor: source.fileDescriptor) == version,
                  try SourceVersion(url) == version else { throw LocalSourceCacheError.sourceChanged }
        } catch let error as LocalSourceCacheError { throw error }
        catch { throw SourceUnavailableError(rootID: rootID, underlying: error) }
    }

    private func read(_ handle: FileHandle, at position: Int, count: Int) throws -> Data {
        try handle.seek(toOffset: UInt64(position))
        guard let data = try handle.read(upToCount: count), data.count == count else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }

    private func fetch(_ index: Int, position: Int, count: Int) throws -> Data {
        if let alternate, let hint {
            if hint.blocks.indices.contains(index),
               let bytes = try? read(alternate, at: position, count: count),
               SHA256.hash(data: bytes) == hint.blocks[index] {
                originalBytes += Int64(count)
                return bytes
            }
            self.alternate = nil // card ejected or changed; use the published original
        }
        do {
            let bytes = try read(source, at: position, count: count)
            remoteBytes += Int64(count)
            return bytes
        } catch { throw SourceUnavailableError(rootID: rootID, underlying: error) }
    }

    private func block(_ index: Int) throws -> Data {
        let position = index * Self.blockSize
        let count = min(Self.blockSize, Int(version.size) - position)
        if hashes[index] == nil {
            let bytes = try fetch(index, position: position, count: count)
            let digest = SHA256.hash(data: bytes)
            if let hint, hint.blocks.indices.contains(index), hint.blocks[index] != digest {
                throw LocalSourceCacheError.sourceChanged
            }
            do {
                try scratch.seek(toOffset: UInt64(position))
                try scratch.write(contentsOf: bytes)
            } catch { throw LocalSourceCacheError.invalidCachedCopy }
            hashes[index] = digest
        }
        guard let data = try? read(scratch, at: position, count: count),
              SHA256.hash(data: data) == hashes[index] else {
            throw LocalSourceCacheError.invalidCachedCopy
        }
        return data
    }

    /// Fill holes in place. Never create a second copy or re-download a hit.
    func complete() async throws {
        try Task.checkCancellation()
        try validate()
        if isComplete { return }
        for index in 0...((Int(version.size) - 1) / Self.blockSize) {
            try Task.checkCancellation()
            try queue.sync {
                if completeVersion == nil { _ = try block(index) }
            }
        }
        try queue.sync {
            try checkVersion()
            try scratch.synchronize()
            let local = try SourceVersion(cacheURL, descriptor: scratch.fileDescriptor)
            guard local == (try? SourceVersion(cacheURL)), local.size == version.size else {
                throw LocalSourceCacheError.invalidCachedCopy
            }
            completeVersion = local
            alternate = nil
        }
    }

    func resourceLoader(_ loader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        if let info = request.contentInformationRequest {
            info.contentType = AVFileType.mp4.rawValue
            info.contentLength = version.size
            info.isByteRangeAccessSupported = true
        }
        respond(request)
        return true
    }

    private func respond(_ request: AVAssetResourceLoadingRequest) {
        guard !request.isCancelled, !request.isFinished else { return }
        guard !stopped else { request.finishLoading(with: CancellationError()); return }
        if let failure { request.finishLoading(with: failure); return }
        do {
            if let data = request.dataRequest {
                let offset = max(data.requestedOffset, data.currentOffset)
                guard offset >= 0, data.requestedOffset >= 0, data.requestedLength >= 0 else {
                    request.finishLoading(with: CocoaError(.fileReadCorruptFile))
                    return
                }
                let startOffset = min(version.size, data.requestedOffset)
                let limit = data.requestsAllDataToEndOfResource ? version.size :
                    startOffset + min(version.size - startOffset, Int64(data.requestedLength))
                if offset < limit {
                    let bytes = try block(Int(offset) / Self.blockSize)
                    let start = Int(offset) % Self.blockSize
                    let count = min(bytes.count - start, Int(limit - offset))
                    guard !request.isCancelled else { return }
                    data.respond(with: bytes.subdata(in: start..<(start + count)))
                    if offset + Int64(count) < limit {
                        queue.async { [weak self] in self?.respond(request) }
                        return
                    }
                }
            }
            if !request.isCancelled { request.finishLoading() }
        } catch {
            failure = error
            if !request.isCancelled { request.finishLoading(with: error) }
        }
    }
}
