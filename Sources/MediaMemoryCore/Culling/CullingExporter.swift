import CryptoKit
import Darwin
import Foundation

public struct CullingExportSource: Sendable {
    public let item: CullingItem
    public let url: URL
    public let selectionContext: CullingExportSelectionContext?

    public init(item: CullingItem, url: URL, selectionContext: CullingExportSelectionContext? = nil) {
        self.item = item
        self.url = url
        self.selectionContext = selectionContext
    }
}

public enum CullingExportError: Error, LocalizedError, Sendable {
    case emptySelection
    case invalidDestination(String)
    case invalidRelativePath(String)
    case duplicateOutputPath(String)
    case sourceFailed(path: String, reason: String)
    case sourceChanged(String)
    case checksumMismatch(String)
    case invalidRange(String)
    case cannotCreatePackage(String)
    case cleanupFailed(path: String, reason: String)

    public var errorDescription: String? {
        switch self {
        case .emptySelection: "请先选择需要导出的原片。"
        case let .invalidDestination(path): "导出目标不是可用的文件夹：\(path)"
        case let .invalidRelativePath(path): "素材相对路径不安全，未开始导出：\(path)"
        case let .duplicateOutputPath(path): "所选素材的输出路径重复，未开始导出：\(path)"
        case let .sourceFailed(path, reason): "无法导出“\(path)”：\(reason) 未生成完成结果目录。"
        case let .sourceChanged(path): "复制期间原片发生变化：\(path)"
        case let .checksumMismatch(path): "复制后的文件与原片不一致：\(path)"
        case let .invalidRange(path): "素材的可用区间超出当前原片时长：\(path)"
        case let .cannotCreatePackage(reason): "无法建立新的导出目录：\(reason)"
        case let .cleanupFailed(path, reason): "导出未完成，临时目录未能清理：\(path)。\(reason)"
        }
    }
}

/// An explicit selection is copied into a new package. Existing destination
/// contents and source files are never overwritten. No media is transcoded,
/// no sidecar is generated, and paired files are not implicitly included.
public actor CullingExporter {
    private let gate = AsyncOperationGate()

    private let sourceCache: LocalSourceCache?

    public init(sourceCache: LocalSourceCache? = nil) {
        self.sourceCache = sourceCache
    }

    /// Returns only a fully copied and verified package. Any failure or a
    /// cancellation before the final rename removes this run's staging folder.
    /// Filesystem calls run off the main actor; cancellation is checked between
    /// bounded chunks, but cannot interrupt a blocked operating-system read.
    public func export(sources: [CullingExportSource], to destination: URL,
                       batchName: String, snapshot: CullingExportSnapshotMetadata? = nil) async throws -> URL {
        try await gate.acquire(priority: .foreground)
        let worker = Task.detached(priority: .utility) { [sourceCache] in
            try await Self.createPackage(sources: sources, destination: destination, batchName: batchName, snapshot: snapshot,
                                         sourceCache: sourceCache)
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                worker.cancel()
            }
            await gate.release()
            return result
        } catch {
            await gate.release()
            throw error
        }
    }

    private struct PlannedSource: Sendable {
        let source: CullingExportSource
        let outputRelativePath: String
    }

    private struct Digest: Equatable, Sendable {
        let byteCount: Int64
        let sha256: String
    }

    private nonisolated static func createPackage(sources: [CullingExportSource], destination: URL,
                                                   batchName: String, snapshot: CullingExportSnapshotMetadata?,
                                                   sourceCache: LocalSourceCache?) async throws -> URL {
        try Task.checkCancellation()
        guard !sources.isEmpty else { throw CullingExportError.emptySelection }
        guard destination.isFileURL,
              (try? destination.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
            throw CullingExportError.invalidDestination(destination.path)
        }
        let plan = try planSources(sources)
        let staging = try createStagingDirectory(in: destination)
        do {
            let inspector = CullingMediaInspector.shared
            var entries: [CullingExportManifestEntry] = []
            var hints = [String: ExportReadHint]()
            // 8 MiB of hashes covers 16 GiB of selected video. Beyond that
            // budget ordinary NAS reads remain available.
            var remainingBlocks = RangeMediaSource.exportBlockLimit
            for planned in plan {
                try Task.checkCancellation()
                let source = planned.source
                let asset = source.item.asset.mediaAsset
                do {
                    _ = try await inspector.verifySource(asset: asset, url: source.url)
                    let before = try FileFingerprint.snapshot(for: source.url)
                    let output = staging.appendingPathComponent(planned.outputRelativePath)
                    let outputHandle = try createOutputFile(in: staging, relativePath: planned.outputRelativePath)
                    let streamed = try copyAndDigest(source: source.url, output: outputHandle)
                    guard try FileFingerprint.snapshot(for: source.url) == before else {
                        throw CullingExportError.sourceChanged(source.url.path)
                    }
                    // Re-read the complete source after copying. Sampled index
                    // fingerprints cannot establish byte-for-byte copy equality.
                    let sourceDigest = try digestFile(source.url)
                    try FileManager.default.setAttributes([.modificationDate: before.modificationDate],
                                                          ofItemAtPath: output.path)
                    // Only a local, already-authorized input can save NAS traffic.
                    let canHandoff = sourceCache != nil && hints.count < 8192 &&
                        (try? source.url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
                    let originalVersion = canHandoff ? try? SourceVersion(source.url) : nil
                    let version = originalVersion != nil ? try? SourceVersion(output) : nil
                    let blockSize = Int64(RangeMediaSource.blockSize)
                    let recordBlocks = version != nil && asset.mediaKind == .video &&
                        output.pathExtension.lowercased() == "mp4" &&
                        RangeMediaSource.eligibleSizes.contains(before.fileSize) &&
                        before.fileSize <= Int64(remainingBlocks) * blockSize
                    let checked = try checkFile(output, recordBlocks: recordBlocks)
                    let copyDigest = checked.digest
                    guard streamed == sourceDigest, sourceDigest == copyDigest,
                          sourceDigest.byteCount == before.fileSize else {
                        throw CullingExportError.checksumMismatch(source.url.path)
                    }
                    guard try FileFingerprint.snapshot(for: source.url) == before else {
                        throw CullingExportError.sourceChanged(source.url.path)
                    }
                    _ = try await inspector.verifySource(asset: asset, url: source.url)
                    try Task.checkCancellation()
                    if let originalVersion, let version, (try? SourceVersion(output)) == version {
                        hints[planned.outputRelativePath] = ExportReadHint(original: source.url,
                            originalVersion: originalVersion, destination: version,
                            sha256: copyDigest.sha256, blocks: checked.blocks)
                        remainingBlocks -= checked.blocks.count
                    }
                    entries.append(CullingExportManifestEntry(
                        assetID: source.item.id, rootID: asset.rootID, sourcePath: source.url.path,
                        sourceRelativePath: asset.relativePath, outputRelativePath: planned.outputRelativePath,
                        mediaKind: asset.mediaKind.rawValue, grade: source.item.currentGrade,
                        fingerprint: asset.fingerprint, isReviewed: source.item.isReviewed,
                        copyKind: asset.mediaKind == .video ? "whole-video-original" : "whole-image-original",
                        durationMS: asset.mediaKind == .video ? asset.durationMS : nil,
                        ranges: asset.mediaKind == .video ? source.item.currentRanges : [],
                        sourceSHA256: sourceDigest.sha256, copySHA256: copyDigest.sha256,
                        byteCount: copyDigest.byteCount, status: "copied", error: nil,
                        gradeSource: source.item.hasManualGrade ? "manual" : source.item.isAutomaticGrade ? "automatic" : "unrated",
                        automaticSuggestion: source.item.isSuggestionCurrent ? source.item.suggestion : nil,
                        selection: source.selectionContext))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw CullingExportError.sourceFailed(path: source.url.path, reason: error.localizedDescription)
                }
            }
            try Task.checkCancellation()
            let manifest = CullingExportManifest(batchName: batchName, exportedAt: Date(),
                selectionPolicy: snapshot?.mode ?? "explicit-selection-only", entries: entries, snapshot: snapshot)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            encoder.dateEncodingStrategy = .iso8601
            try writeExclusive(encoder.encode(manifest), to: staging.appendingPathComponent("selection.json"))
            try writeExclusive(Data(csv(entries).utf8), to: staging.appendingPathComponent("selection.csv"))
            try Task.checkCancellation()
            // Commit point: after an exclusive rename, the complete package is
            // owned by the user and must not be removed for late cancellation.
            let package = try publish(staging: staging, destination: destination, batchName: batchName)
            if let sourceCache {
                var published = [String: ExportReadHint]()
                for (relativePath, hint) in hints {
                    published[package.appendingPathComponent(relativePath).standardizedFileURL.path] = hint
                }
                await sourceCache.acceptExport(published)
            }
            return package
        } catch {
            let failure = error
            do { try FileManager.default.removeItem(at: staging) }
            catch {
                throw CullingExportError.cleanupFailed(path: staging.path,
                    reason: "\(failure.localizedDescription)；\(error.localizedDescription)")
            }
            throw failure
        }
    }

    private nonisolated static func planSources(_ sources: [CullingExportSource]) throws -> [PlannedSource] {
        var paths = Set<String>()
        var rootDirectories: [String: String] = [:]
        return try sources.map { source in
            try Task.checkCancellation()
            let item = source.item
            let path = item.asset.relativePath
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\\"), !path.contains("\0"),
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
                throw CullingExportError.invalidRelativePath(path)
            }
            let rootDirectory: String
            if let existing = rootDirectories[item.asset.rootID] {
                rootDirectory = existing
            } else {
                var rootURL = source.url
                for _ in components { rootURL.deleteLastPathComponent() }
                let number = String(format: "%02d", rootDirectories.count + 1)
                rootDirectory = "\(number)-\(safePackageName(rootURL.lastPathComponent))"
                rootDirectories[item.asset.rootID] = rootDirectory
            }
            let output = "originals/\(rootDirectory)/\(path)"
            guard paths.insert(output).inserted else { throw CullingExportError.duplicateOutputPath(path) }
            if item.asset.mediaKind == .video,
               item.currentRanges.contains(where: { $0.startMS < 0 || $0.startMS >= $0.endMS || $0.endMS > item.asset.durationMS }) {
                throw CullingExportError.invalidRange(path)
            }
            return PlannedSource(source: source, outputRelativePath: output)
        }
    }

    private nonisolated static func createStagingDirectory(in destination: URL) throws -> URL {
        for _ in 0..<8 {
            try Task.checkCancellation()
            let candidate = destination.appendingPathComponent(".media-memory-export-\(UUID().uuidString)", isDirectory: true)
            if mkdir(candidate.path, mode_t(S_IRWXU)) == 0 { return candidate }
            let code = errno
            if code != EEXIST { throw posixError(code, path: candidate.path) }
        }
        throw CullingExportError.cannotCreatePackage("无法分配唯一的临时目录。")
    }

    private nonisolated static func publish(staging: URL, destination: URL, batchName: String) throws -> URL {
        let safeName = safePackageName(batchName)
        for _ in 0..<8 {
            try Task.checkCancellation()
            let output = destination.appendingPathComponent("\(safeName)-selection-\(UUID().uuidString)", isDirectory: true)
            // RENAME_EXCL is atomic and fails if anything already occupies the
            // output name. There is no check-then-overwrite fallback.
            if renamex_np(staging.path, output.path, UInt32(RENAME_EXCL)) == 0 { return output }
            let code = errno
            if code != EEXIST { throw posixError(code, path: output.path) }
        }
        throw CullingExportError.cannotCreatePackage("无法分配唯一的结果目录。")
    }

    private nonisolated static func safePackageName(_ name: String) -> String {
        var result = ""
        for character in name.trimmingCharacters(in: .whitespacesAndNewlines) {
            let value = String(character)
            let safe = value.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) || $0 == "/" || $0 == "\\" || $0 == ":" } ? "_" : value
            if result.utf8.count + safe.utf8.count > 100 { break }
            result += safe
        }
        let visibleName = result.trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return visibleName.isEmpty ? "Media" : visibleName
    }

    private nonisolated static func copyAndDigest(source: URL, output: FileHandle) throws -> Digest {
        defer { try? output.close() }
        let input = try readOnlyRegularFile(source)
        defer { try? input.close() }
        var hasher = SHA256()
        var byteCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let bytes = try input.read(upToCount: 1_024 * 1_024), !bytes.isEmpty else { break }
            try Task.checkCancellation()
            try output.write(contentsOf: bytes)
            hasher.update(data: bytes)
            byteCount += Int64(bytes.count)
        }
        try output.synchronize()
        return Digest(byteCount: byteCount, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined())
    }

    private nonisolated static func digestFile(_ url: URL) throws -> Digest {
        try checkFile(url, recordBlocks: false).digest
    }

    private nonisolated static func checkFile(
        _ url: URL, recordBlocks: Bool
    ) throws -> (digest: Digest, blocks: [SHA256.Digest]) {
        let input = try readOnlyRegularFile(url)
        defer { try? input.close() }
        var blocks = [SHA256.Digest]()
        var aligned = recordBlocks
        var hasher = SHA256()
        var byteCount: Int64 = 0
        while true {
            try Task.checkCancellation()
            guard let bytes = try input.read(upToCount: 1_024 * 1_024), !bytes.isEmpty else { break }
            hasher.update(data: bytes)
            if aligned {
                let size = RangeMediaSource.blockSize
                // A short non-final read invalidates only the optional hint.
                if byteCount % Int64(size) != 0 || blocks.count + (bytes.count + size - 1) / size > RangeMediaSource.exportBlockLimit {
                    aligned = false
                    blocks.removeAll()
                } else {
                    for offset in stride(from: 0, to: bytes.count, by: size) {
                        blocks.append(SHA256.hash(data: bytes[offset..<min(bytes.count, offset + size)]))
                    }
                }
            }
            byteCount += Int64(bytes.count)
        }
        try Task.checkCancellation()
        return (Digest(byteCount: byteCount, sha256: hasher.finalize().map { String(format: "%02x", $0) }.joined()), blocks)
    }

    /// Directory-relative operations keep every output ancestor within our
    /// fresh staging tree, and reject symlinks at every component.
    private nonisolated static func createOutputFile(in staging: URL, relativePath: String) throws -> FileHandle {
        let components = relativePath.split(separator: "/").map(String.init)
        var directory = open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw posixError(errno, path: staging.path) }
        defer { close(directory) }
        for component in components.dropLast() {
            try Task.checkCancellation()
            if mkdirat(directory, component, mode_t(S_IRWXU)) != 0, errno != EEXIST {
                throw posixError(errno, path: relativePath)
            }
            let next = openat(directory, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else { throw posixError(errno, path: relativePath) }
            close(directory)
            directory = next
        }
        guard let name = components.last else { throw CullingExportError.invalidRelativePath(relativePath) }
        let descriptor = openat(directory, name,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw posixError(errno, path: relativePath) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private nonisolated static func readOnlyRegularFile(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw posixError(errno, path: url.path) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            let code = errno
            close(descriptor)
            throw posixError(code, path: url.path)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            close(descriptor)
            throw MediaScanError.invalidRegularFile(url.path)
        }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private nonisolated static func exclusiveHandle(_ url: URL) throws -> FileHandle {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(S_IRUSR | S_IWUSR))
        guard descriptor >= 0 else { throw posixError(errno, path: url.path) }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private nonisolated static func writeExclusive(_ data: Data, to url: URL) throws {
        try Task.checkCancellation()
        let output = try exclusiveHandle(url)
        defer { try? output.close() }
        try output.write(contentsOf: data)
        try output.synchronize()
    }

    private nonisolated static func posixError(_ code: Int32, path: String) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: path])
    }

    private nonisolated static func csv(_ entries: [CullingExportManifestEntry]) throws -> String {
        let header = "asset_id,root_id,source_path,source_relative_path,output_relative_path,media_kind,grade,fingerprint,is_reviewed,copy_kind,duration_ms,ranges_ms_json,source_sha256,copy_sha256,byte_count,status,error,grade_source,automatic_analysis_json,selection_source,selection_context_json"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var rows = [header]
        for entry in entries {
            let ranges = String(decoding: try encoder.encode(entry.ranges), as: UTF8.self)
            let automatic = try entry.automaticSuggestion.map { String(decoding: try encoder.encode($0), as: UTF8.self) } ?? ""
            let cells = [
                csvCell(entry.assetID), csvCell(entry.rootID), csvCell(entry.sourcePath),
                csvCell(entry.sourceRelativePath), csvCell(entry.outputRelativePath), csvCell(entry.mediaKind),
                csvCell(entry.grade.map(String.init) ?? "", literalNumber: true), csvCell(entry.fingerprint),
                csvCell(String(entry.isReviewed)), csvCell(entry.copyKind),
                csvCell(entry.durationMS.map(String.init) ?? "", literalNumber: true), csvCell(ranges),
                csvCell(entry.sourceSHA256), csvCell(entry.copySHA256),
                csvCell(String(entry.byteCount), literalNumber: true), csvCell(entry.status), csvCell(entry.error ?? ""),
                csvCell(entry.gradeSource ?? "unknown"),
                csvCell(automatic), csvCell(entry.selection?.source ?? "explicit"),
                csvCell(try entry.selection.map { String(decoding: try encoder.encode($0), as: UTF8.self) } ?? "")
            ]
            rows.append(cells.joined(separator: ","))
        }
        return rows.joined(separator: "\r\n") + "\r\n"
    }

    private nonisolated static func csvCell(_ value: String, literalNumber: Bool = false) -> String {
        // JSON retains exact strings. The CSV display form neutralizes formula
        // prefixes in untrusted names when opened by spreadsheet applications.
        let first = value.drop(while: { $0.isWhitespace }).first
        let safe = !literalNumber && first.map({ "=+-@".contains($0) }) == true ? "'" + value : value
        return "\"" + safe.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

struct CullingExportManifest: Codable, Sendable {
    var schemaVersion = 4
    var status = "complete"
    let batchName: String
    let exportedAt: Date
    var selectionPolicy = "explicit-selection-only"
    var rangeTimeUnit = "milliseconds-from-start"
    let entries: [CullingExportManifestEntry]
    var snapshot: CullingExportSnapshotMetadata? = nil
}

struct CullingExportManifestEntry: Codable, Sendable {
    let assetID: String
    let rootID: String
    let sourcePath: String
    let sourceRelativePath: String
    let outputRelativePath: String
    let mediaKind: String
    let grade: Int?
    let fingerprint: String
    let isReviewed: Bool
    let copyKind: String
    let durationMS: Int64?
    let ranges: [CullingRange]
    let sourceSHA256: String
    let copySHA256: String
    let byteCount: Int64
    let status: String
    let error: String?
    var gradeSource: String? = nil
    var automaticSuggestion: CullingSuggestion? = nil
    var selection: CullingExportSelectionContext? = nil

    enum CodingKeys: String, CodingKey {
        case assetID, rootID, sourcePath, sourceRelativePath, outputRelativePath, mediaKind, grade,
             fingerprint, isReviewed, copyKind, durationMS, ranges, sourceSHA256, copySHA256, byteCount, status, error, gradeSource, automaticSuggestion, selection
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(assetID, forKey: .assetID); try values.encode(rootID, forKey: .rootID)
        try values.encode(sourcePath, forKey: .sourcePath); try values.encode(sourceRelativePath, forKey: .sourceRelativePath)
        try values.encode(outputRelativePath, forKey: .outputRelativePath); try values.encode(mediaKind, forKey: .mediaKind)
        try values.encode(grade, forKey: .grade); try values.encode(fingerprint, forKey: .fingerprint)
        try values.encode(isReviewed, forKey: .isReviewed); try values.encode(copyKind, forKey: .copyKind)
        try values.encode(durationMS, forKey: .durationMS); try values.encode(ranges, forKey: .ranges)
        try values.encode(sourceSHA256, forKey: .sourceSHA256); try values.encode(copySHA256, forKey: .copySHA256)
        try values.encode(byteCount, forKey: .byteCount); try values.encode(status, forKey: .status)
        try values.encode(error, forKey: .error)
        try values.encodeIfPresent(gradeSource, forKey: .gradeSource)
        try values.encodeIfPresent(automaticSuggestion, forKey: .automaticSuggestion)
        try values.encodeIfPresent(selection, forKey: .selection)
    }
}
