import Foundation

/// Explicitly opened culling sources. This registry never joins the indexing queues.
/// Bookmarks are kept apart from display snapshots; each read checks a live registered root.
public actor CullingSourceCatalog {
    private struct Root: Codable, Equatable, Sendable {
        var id: String
        var path: String
        var bookmark: Data
        var isDirectory: Bool
    }
    private struct State: Codable {
        var version = 1
        var roots: [Root] = []
        var assets: [CullingAssetSnapshot] = []
    }
    public struct Update: Sendable {
        public let assets: [MediaAssetRecord]
        public let completed: Int
        public let total: Int
        public let issues: [String]
    }
    private let url: URL
    private var state: State
    private var access: [String: SecurityScopedLibrary] = [:]
    private var importing = false
    /// Prevent an in-flight import's old knownAssets snapshot from reviving a moved identity.
    private var retiredPathsByAssetID: [String: Set<String>] = [:]

    public init(url: URL) throws {
        self.url = url
        if FileManager.default.fileExists(atPath: url.path) {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url))
            guard state.version == 1 else { throw CocoaError(.fileReadUnknown) }
        } else { state = State() }
    }

    public func assets() -> [MediaAssetRecord] { state.assets.map(\.mediaAsset) }

    /// Reconciles only already registered identities. A newer library observation cannot
    /// grant source access, and a changed fingerprint is adopted only after reading the
    /// current file through this catalog's existing authorization.
    public func reconcile(knownAssets: [MediaAssetRecord]) async throws -> [MediaAssetRecord] {
        var knownByID: [String: MediaAssetRecord] = [:]
        for known in knownAssets where knownByID[known.id].map({ $0.lastSeenAt < known.lastSeenAt }) ?? true {
            knownByID[known.id] = known
        }
        var replacements: [(CullingAssetSnapshot, CullingAssetSnapshot)] = []
        var removals: [CullingAssetSnapshot] = []
        for stored in state.assets {
            try Task.checkCancellation()
            guard let known = knownByID[stored.id], known.lastSeenAt > stored.lastSeenAt else { continue }
            if known.standardizedPath != stored.standardizedPath {
                // Moving a library identity does not move a separately granted source scope.
                removals.append(stored)
                continue
            }
            if known.fingerprint != stored.fingerprint {
                guard known.status == .ready, known.isPlayable else { continue }
                do {
                    guard let authorized = try await authorizedSource(assetID: stored.id),
                          authorized.0.fingerprint == stored.fingerprint else { continue }
                    _ = try await CullingMediaInspector.shared.verifySource(asset: known, url: authorized.1)
                } catch is CancellationError { throw CancellationError() }
                catch { continue } // A stale/uncertain library observation must not undo direct evidence.
            }
            var updated = CullingAssetSnapshot(known)
            updated.rootID = stored.rootID
            updated.relativePath = stored.relativePath
            updated.firstSeenAt = stored.firstSeenAt
            var substantive = updated
            substantive.lastSeenAt = stored.lastSeenAt
            guard substantive != stored else { continue }
            replacements.append((stored, updated))
        }
        try Task.checkCancellation()
        // Reads above may suspend. Apply only patches whose original record is still current,
        // onto the latest state so another import/reconciliation is never overwritten.
        var changed = state
        var retired: [CullingAssetSnapshot] = []
        var didChange = false
        for (previous, updated) in replacements {
            guard let index = changed.assets.firstIndex(where: { $0 == previous }) else { continue }
            changed.assets[index] = updated
            didChange = true
        }
        for previous in removals where changed.assets.contains(previous) {
            changed.assets.removeAll { $0.id == previous.id }
            retired.append(previous)
            didChange = true
        }
        if didChange {
            try save(changed)
            state = changed
            for previous in retired { retiredPathsByAssetID[previous.id, default: []].insert(previous.standardizedPath) }
        }
        return assets()
    }

    /// Yields committed chunks so selection can begin while the remaining files are inspected.
    public func open(_ urls: [URL], knownAssets: [MediaAssetRecord] = [],
                     onUpdate: @Sendable (Update) async throws -> Void) async throws {
        guard !importing else { throw CocoaError(.fileLocking) }
        importing = true
        defer { importing = false }
        let scanner = MediaScanner()
        var seen = Set<String>()
        for input in urls {
            try Task.checkCancellation()
            guard input.isFileURL else { throw CocoaError(.fileReadUnsupportedScheme) }
            let source = input.standardizedFileURL.resolvingSymlinksInPath()
            guard seen.insert(source.path).inserted else { continue }
            let isDirectory = try source.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let bookmark = try await LibraryAuthorization.createReadOnlyBookmarkAsync(for: source)
            try Task.checkCancellation()
            let scope = try await LibraryAuthorization.resolveAsync(bookmark: bookmark)
            try Task.checkCancellation()
            guard scope.url.standardizedFileURL.resolvingSymlinksInPath().path == source.path,
                  source.resolvingSymlinksInPath().path == source.path else {
                throw CullingStoreError.sourceUnavailable(source.path)
            }
            var root = state.roots.first { $0.path == source.path }
                ?? Root(id: UUID().uuidString, path: source.path, bookmark: bookmark, isDirectory: isDirectory)
            root.bookmark = bookmark
            root.isDirectory = isDirectory
            var registered = state
            registered.roots.removeAll { $0.id == root.id }
            registered.roots.append(root)
            try save(registered)
            state = registered
            access[root.id] = scope
            if isDirectory {
                let enumeration = try await PipelineTiming.measure("culling_enumeration", id: PipelineTiming.cullingID) {
                    try await scanner.enumerateRoot(rootURL: source)
                }
                try Task.checkCancellation()
                let candidates = enumeration.candidates.sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
                if candidates.isEmpty {
                    try await onUpdate(Update(assets: [], completed: 0, total: 0, issues: enumeration.errors))
                    try Task.checkCancellation()
                }
                for offset in stride(from: 0, to: candidates.count, by: 64) {
                    try Task.checkCancellation()
                    let end = min(offset + 64, candidates.count)
                    var issues: [String] = []
                    let contained = candidates[offset..<end].filter { candidate in
                        do { _ = try checkedSourceURL(path: candidate.standardizedPath, root: root); return true }
                        catch { issues.append("\(candidate.relativePath)：\(error.localizedDescription)"); return false }
                    }
                    let result = try await scanner.probeFiles(rootURL: source, candidates: contained)
                    try Task.checkCancellation()
                    let (records, commitIssues) = try commit(result.assets, root: root, knownAssets: knownAssets)
                    issues += result.errors + commitIssues
                    if result.unstableFileCount > 0 { issues.append("\(result.unstableFileCount) 个文件仍在写入，尚未加入；复制完成后可再次添加。") }
                    if offset == 0 { issues += enumeration.errors }
                    try await onUpdate(Update(assets: records, completed: end, total: candidates.count, issues: issues))
                    try Task.checkCancellation()
                }
            } else {
                _ = try checkedSourceURL(path: source.path, root: root)
                let result = try await scanner.scanFile(fileURL: source)
                try Task.checkCancellation()
                let (records, commitIssues) = try commit(result.assets, root: root, knownAssets: knownAssets)
                var issues = result.errors + commitIssues
                if result.unstableFileCount > 0 { issues.append("\(source.lastPathComponent) 仍在写入，尚未加入。") }
                try await onUpdate(Update(assets: records, completed: 1, total: 1, issues: issues))
                try Task.checkCancellation()
            }
        }
    }

    public func authorizedSource(assetID: String) async throws -> (MediaAssetRecord, URL)? {
        try Task.checkCancellation()
        guard let asset = state.assets.first(where: { $0.id == assetID }) else { return nil }
        guard let root = state.roots.first(where: { $0.id == asset.rootID }) else {
            throw CullingStoreError.sourceUnavailable(assetID)
        }
        let scope: SecurityScopedLibrary
        if let cached = access[root.id] { scope = cached }
        else {
            scope = try await LibraryAuthorization.resolveAsync(bookmark: root.bookmark)
        }
        try Task.checkCancellation()
        let rootPath = scope.url.standardizedFileURL.resolvingSymlinksInPath().path
        guard rootPath == root.path,
              state.roots.first(where: { $0.id == root.id }) == root,
              state.assets.first(where: { $0.id == assetID }) == asset else {
            throw CullingStoreError.sourceUnavailable(assetID)
        }
        let currentURL = try checkedSourceURL(path: asset.standardizedPath, root: root)
        access[root.id] = scope
        return (asset.mediaAsset, currentURL)
    }

    private func commit(_ scanned: [ScannedMediaAsset], root: Root,
                        knownAssets: [MediaAssetRecord]) throws -> ([MediaAssetRecord], [String]) {
        try Task.checkCancellation()
        var changed = state
        var records: [MediaAssetRecord] = []
        var issues: [String] = []
        for file in scanned where file.status == .ready && file.isPlayable {
            do { _ = try checkedSourceURL(path: file.standardizedPath, root: root) }
            catch { issues.append("\(file.relativePath)：\(error.localizedDescription)"); continue }
            let previous = changed.assets.first { $0.standardizedPath == file.standardizedPath }
            let known = knownAssets.first {
                $0.standardizedPath == file.standardizedPath
                    && retiredPathsByAssetID[$0.id]?.contains(file.standardizedPath) != true
            }
            let record = MediaAssetRecord(id: previous?.id ?? known?.id ?? UUID().uuidString,
                rootID: root.id, relativePath: file.relativePath, standardizedPath: file.standardizedPath,
                fileSize: file.fileSize, modificationDate: file.modificationDate, durationMS: file.durationMS,
                videoTrackCount: file.videoTrackCount, audioTrackCount: file.audioTrackCount,
                isPlayable: file.isPlayable, fingerprint: file.fingerprint, status: file.status,
                errorMessage: file.errorMessage, firstSeenAt: previous?.firstSeenAt ?? known?.firstSeenAt ?? Date(),
                lastSeenAt: Date(), mediaKind: file.mediaKind, pixelWidth: file.pixelWidth, pixelHeight: file.pixelHeight)
            changed.assets.removeAll { $0.id == record.id }
            changed.assets.append(CullingAssetSnapshot(record))
            records.append(record)
        }
        if !records.isEmpty {
            try save(changed)
            state = changed
        }
        return (records, issues)
    }

    private func checkedSourceURL(path: String, root: Root) throws -> URL {
        let source = URL(fileURLWithPath: path).standardizedFileURL
        let resolved = source.resolvingSymlinksInPath()
        let prefix = root.path == "/" ? "/" : root.path + "/"
        guard resolved.path == path,
              root.isDirectory ? path.hasPrefix(prefix) : path == root.path,
              FileManager.default.isReadableFile(atPath: path),
              try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
            throw CullingStoreError.sourceUnavailable(path)
        }
        return resolved
    }

    private func save(_ value: State) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(value).write(to: url, options: .atomic)
    }
}
