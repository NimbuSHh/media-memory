import CoreGraphics
import Foundation
import ImageIO
@testable import MediaMemoryCore
import XCTest

final class CullingSourceCatalogTests: XCTestCase {
    func testStablePathsPreserveKnownIdentityWithoutMergingEqualFilenamesAndAuthorizeAfterRestart() async throws {
        let temporary = try TestDirectory()
        let first = try picture(temporary.url.appending(path: "one/same.png"))
        let second = try picture(temporary.url.appending(path: "two/same.png"), red: 0.2)
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        let known = knownAsset(id: "library-id", url: first)
        let updates = Updates()
        try await catalog.open([first, first.deletingLastPathComponent().appending(path: "./same.png"), second],
                               knownAssets: [known]) { await updates.add($0) }
        let initial = await catalog.assets()
        XCTAssertEqual(initial.count, 2)
        XCTAssertEqual(initial.first { $0.standardizedPath == first.path }?.id, known.id)
        XCTAssertEqual(Set(initial.map(\.id)).count, 2)
        XCTAssertNotEqual(initial.first?.rootID, known.rootID)
        let emitted = await updates.values
        XCTAssertEqual(emitted.flatMap(\.assets).count, 2)

        let reopened = try CullingSourceCatalog(url: catalogURL)
        for asset in initial {
            let authorized = try await reopened.authorizedSource(assetID: asset.id)
            XCTAssertEqual(authorized?.0, asset)
            XCTAssertEqual(authorized?.1.path, asset.standardizedPath)
        }
        try await reopened.open([second, first]) { _ in }
        let again = await reopened.assets()
        XCTAssertEqual(Dictionary(uniqueKeysWithValues: again.map { ($0.standardizedPath, $0.id) }),
                       Dictionary(uniqueKeysWithValues: initial.map { ($0.standardizedPath, $0.id) }))
    }

    func testReplacingContentKeepsIdentityAndInvalidatesItsPriorCullingReview() async throws {
        let temporary = try TestDirectory()
        let source = try picture(temporary.url.appending(path: "shoot/source.png"))
        let catalog = try CullingSourceCatalog(url: temporary.url.appending(path: "catalog.json"))
        try await catalog.open([source]) { _ in }
        let firstAssets = await catalog.assets()
        let first = try XCTUnwrap(firstAssets.first)
        let store = try CullingStore(url: temporary.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "拍摄", assets: firstAssets)
        _ = try await store.applyGrade(batchID: batch.id, targets: [CullingMutationTarget(
            assetID: first.id, sourceFingerprint: first.fingerprint, expectedAnnotationRevision: 0,
            verifiedSourceFingerprint: first.fingerprint)], grade: 5, markReviewed: true)
        _ = try await store.finishBatch(id: batch.id)

        _ = try picture(source, red: 0.1)
        try await catalog.open([source]) { _ in }
        let updated = await catalog.assets()
        XCTAssertEqual(updated.count, 1)
        XCTAssertEqual(updated[0].id, first.id)
        XCTAssertNotEqual(updated[0].fingerprint, first.fingerprint)
        try await store.synchronizeAssets(updated)
        let refreshed = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(refreshed?.items[0].annotation.grade, 5)
        XCTAssertNil(refreshed?.items[0].currentGrade)
        XCTAssertEqual(refreshed?.isComplete, false)
    }

    func testReconcileAdoptsVerifiedNewContentAndPreservesIndependentAuthorizationAfterRestart() async throws {
        let temporary = try TestDirectory()
        let source = try picture(temporary.url.appending(path: "shoot/source.png"))
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        try await catalog.open([source]) { _ in }
        let firstAssets = await catalog.assets()
        let first = try XCTUnwrap(firstAssets.first)
        _ = try picture(source, red: 0.1)
        let scan = try await MediaScanner().scanFile(fileURL: source)
        let probed = try XCTUnwrap(scan.assets.first)
        var known = CullingAssetSnapshot(first)
        known.rootID = "different-library-root"; known.relativePath = "library/source.png"
        known.fingerprint = probed.fingerprint; known.fileSize = probed.fileSize
        known.modificationDate = probed.modificationDate; known.lastSeenAt = first.lastSeenAt.addingTimeInterval(60)
        let reconciled = try await catalog.reconcile(knownAssets: [known.mediaAsset])
        XCTAssertEqual(reconciled[0].id, first.id)
        XCTAssertEqual(reconciled[0].fingerprint, probed.fingerprint)
        XCTAssertEqual(reconciled[0].rootID, first.rootID)
        XCTAssertEqual(reconciled[0].relativePath, first.relativePath)

        let reopened = try CullingSourceCatalog(url: catalogURL)
        let restored = await reopened.assets()
        XCTAssertEqual(restored, reconciled)
        let afterLibraryRemoval = try await reopened.reconcile(knownAssets: [])
        XCTAssertEqual(afterLibraryRemoval, reconciled)
        let authorized = try await reopened.authorizedSource(assetID: first.id)
        XCTAssertEqual(authorized?.0.fingerprint, probed.fingerprint)
        XCTAssertEqual(authorized?.1.path, source.path)
    }

    func testLaterLibraryTimestampCannotRollBackDirectFingerprintOrRestoreOldCompletion() async throws {
        let temporary = try TestDirectory()
        let source = try picture(temporary.url.appending(path: "source.png"))
        let catalog = try CullingSourceCatalog(url: temporary.url.appending(path: "catalog.json"))
        try await catalog.open([source]) { _ in }
        let original = await catalog.assets()
        let store = try CullingStore(url: temporary.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "不能恢复旧审阅", assets: original)
        let first = try XCTUnwrap(original.first)
        _ = try await store.applyGrade(batchID: batch.id, targets: [CullingMutationTarget(
            assetID: first.id, sourceFingerprint: first.fingerprint, expectedAnnotationRevision: 0,
            verifiedSourceFingerprint: first.fingerprint)], grade: 5, markReviewed: true)
        _ = try await store.finishBatch(id: batch.id)
        _ = try picture(source, red: 0.1)
        try await catalog.open([source]) { _ in }
        let current = await catalog.assets()
        try await store.synchronizeAssets(current)
        var stale = CullingAssetSnapshot(first)
        stale.lastSeenAt = current[0].lastSeenAt.addingTimeInterval(60)

        let reconciled = try await catalog.reconcile(knownAssets: [stale.mediaAsset])
        XCTAssertEqual(reconciled, current)
        try await store.synchronizeAssets(reconciled)
        let result = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(result?.items[0].annotation.grade, 5)
        XCTAssertNil(result?.items[0].currentGrade)
        XCTAssertEqual(result?.isComplete, false)
    }

    func testMovedLibraryIdentityRetiresOldDirectRegistrationWithoutMovingItsAuthorization() async throws {
        let temporary = try TestDirectory()
        let source = try picture(temporary.url.appending(path: "old/source.png"))
        let movedURL = try picture(temporary.url.appending(path: "new/source.png"))
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        try await catalog.open([source]) { _ in }
        let original = await catalog.assets()
        let first = try XCTUnwrap(original.first)
        let store = try CullingStore(url: temporary.url.appending(path: "culling.sqlite"))
        let batch = try await store.createBatch(name: "已移走", assets: original)
        _ = try await store.applyGrade(batchID: batch.id, targets: [CullingMutationTarget(
            assetID: first.id, sourceFingerprint: first.fingerprint, expectedAnnotationRevision: 0)], grade: 4)
        var moved = CullingAssetSnapshot(first)
        moved.rootID = "library-root"; moved.standardizedPath = movedURL.path
        moved.lastSeenAt = first.lastSeenAt.addingTimeInterval(60)
        let reconciled = try await catalog.reconcile(knownAssets: [moved.mediaAsset])
        XCTAssertTrue(reconciled.isEmpty)
        let unauthorized = try await catalog.authorizedSource(assetID: first.id)
        XCTAssertNil(unauthorized)
        let reopened = try CullingSourceCatalog(url: catalogURL)
        let afterRemoval = try await reopened.reconcile(knownAssets: [])
        XCTAssertTrue(afterRemoval.isEmpty)
        try await store.synchronizeAssets([moved.mediaAsset])
        try await store.synchronizeAssets([])
        let retained = try await store.loadBatch(id: batch.id)
        XCTAssertEqual(retained?.items[0].asset.standardizedPath, movedURL.path)
        XCTAssertEqual(retained?.items[0].annotation.grade, 4)
        XCTAssertEqual(retained?.items[0].isAvailable, false)
    }

    func testReconcileSkipsNoOpWritesAndDoesNotPublishFailedMetadataChanges() async throws {
        let temporary = try TestDirectory()
        let source = try picture(temporary.url.appending(path: "source.png"))
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        try await catalog.open([source]) { _ in }
        let original = await catalog.assets()
        let before = try Data(contentsOf: catalogURL)
        var known = CullingAssetSnapshot(original[0])
        known.lastSeenAt = known.lastSeenAt.addingTimeInterval(60)
        let noOp = try await catalog.reconcile(knownAssets: [known.mediaAsset, knownAsset(id: "unregistered", url: source)])
        XCTAssertEqual(noOp, original)
        XCTAssertEqual(try Data(contentsOf: catalogURL), before)

        try FileManager.default.removeItem(at: catalogURL)
        try FileManager.default.createDirectory(at: catalogURL, withIntermediateDirectories: false)
        known.status = .missing
        do { _ = try await catalog.reconcile(knownAssets: [known.mediaAsset]); XCTFail("Failed persistence must propagate") }
        catch { }
        let afterFailure = await catalog.assets()
        XCTAssertEqual(afterFailure, original)
    }

    func testDirectoryPublishesCommittedChunksAndRejectsReentrantImport() async throws {
        let temporary = try TestDirectory()
        let directory = temporary.url.appending(path: "shoot")
        for index in 0..<65 { _ = try picture(directory.appending(path: String(format: "%03d.png", index))) }
        let catalog = try CullingSourceCatalog(url: temporary.url.appending(path: "catalog.json"))
        let updates = Updates()
        try await catalog.open([directory]) { update in
            let committed = await catalog.assets()
            await updates.add(update, committed: committed.count)
            do {
                try await catalog.open([directory]) { _ in }
                XCTFail("Reentrant import must not replace the active import")
            } catch let error as CocoaError { XCTAssertEqual(error.code, .fileLocking) }
        }
        let values = await updates.values
        let counts = await updates.committedCounts
        XCTAssertEqual(values.map { $0.assets.count }, [64, 1])
        XCTAssertEqual(values.map(\.completed), [64, 65])
        XCTAssertEqual(values.map(\.total), [65, 65])
        XCTAssertEqual(counts, [64, 65])
        XCTAssertEqual(values.flatMap(\.assets).map(\.relativePath), (0..<65).map { String(format: "%03d.png", $0) })
    }

    func testCancellationInFinalCallbackThrowsButKeepsAlreadyCommittedChunkAndReleasesImportLock() async throws {
        let temporary = try TestDirectory()
        let source = try picture(temporary.url.appending(path: "source.png"))
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        let task = Task {
            try await catalog.open([source]) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { try await task.value; XCTFail("Cancellation must reach the caller") }
        catch is CancellationError { }
        let reopened = try CullingSourceCatalog(url: catalogURL)
        let saved = await reopened.assets()
        XCTAssertEqual(saved.count, 1)
        try await catalog.open([source]) { _ in }
        let afterRetry = await catalog.assets()
        XCTAssertEqual(afterRetry.map(\.id), saved.map(\.id))
    }

    func testRootWriteFailureDoesNotPublishAnUncommittedRootInMemory() async throws {
        let temporary = try TestDirectory()
        let first = try picture(temporary.url.appending(path: "first.png"))
        let second = try picture(temporary.url.appending(path: "second.png"))
        let storage = temporary.url.appending(path: "storage")
        let catalogURL = storage.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        try Data("blocks directory creation".utf8).write(to: storage)
        do { try await catalog.open([first]) { _ in }; XCTFail("Write failure must propagate") }
        catch { XCTAssertFalse(error is CancellationError) }
        let empty = await catalog.assets()
        XCTAssertTrue(empty.isEmpty)

        try FileManager.default.removeItem(at: storage)
        try await catalog.open([second]) { _ in }
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: catalogURL)) as? [String: Any])
        let roots = try XCTUnwrap(object["roots"] as? [[String: Any]])
        XCTAssertEqual(roots.count, 1)
        XCTAssertEqual(roots[0]["path"] as? String, second.path)
    }

    func testChunkWriteFailureNeverPublishesTheFailedChunk() async throws {
        let temporary = try TestDirectory()
        let directory = temporary.url.appending(path: "shoot")
        for index in 0..<65 { _ = try picture(directory.appending(path: String(format: "%03d.png", index))) }
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let backupURL = temporary.url.appending(path: "saved.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        let updates = Updates()
        do {
            try await catalog.open([directory]) { update in
                await updates.add(update)
                if update.completed == 64 {
                    try FileManager.default.copyItem(at: catalogURL, to: backupURL)
                    try FileManager.default.removeItem(at: catalogURL)
                    try FileManager.default.createDirectory(at: catalogURL, withIntermediateDirectories: false)
                }
            }
            XCTFail("Failed final-chunk write must propagate")
        } catch { XCTAssertFalse(error is CancellationError) }
        let emitted = await updates.values
        let memory = await catalog.assets()
        let persistedCatalog = try CullingSourceCatalog(url: backupURL)
        let persisted = await persistedCatalog.assets()
        XCTAssertEqual(emitted.map { $0.assets.count }, [64])
        XCTAssertEqual(memory, persisted)
        XCTAssertEqual(memory.count, 64)
    }

    func testDirectorySymlinksCannotImportOrAuthorizeOutsideFiles() async throws {
        let temporary = try TestDirectory()
        let directory = temporary.url.appending(path: "shoot")
        let inside = try picture(directory.appending(path: "inside.png"))
        let outside = try picture(temporary.url.appending(path: "outside/secret.png"))
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "escape.png"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "escape-dir"), withDestinationURL: outside.deletingLastPathComponent())
        let catalogURL = temporary.url.appending(path: "catalog.json")
        let catalog = try CullingSourceCatalog(url: catalogURL)
        try await catalog.open([directory]) { _ in }
        let imported = await catalog.assets()
        XCTAssertEqual(imported.map(\.standardizedPath), [inside.path])
        _ = try await catalog.authorizedSource(assetID: imported[0].id)
        try FileManager.default.removeItem(at: inside)
        try FileManager.default.createSymbolicLink(at: inside, withDestinationURL: outside)
        do { _ = try await catalog.authorizedSource(assetID: imported[0].id); XCTFail("Cached scope must not allow escape") }
        catch { }
        let reopened = try CullingSourceCatalog(url: catalogURL)
        do { _ = try await reopened.authorizedSource(assetID: imported[0].id); XCTFail("Restored scope must not allow escape") }
        catch { }
    }

    func testCandidateReplacedByOutsideSymlinkBetweenChunksIsRejected() async throws {
        let temporary = try TestDirectory()
        let directory = temporary.url.appending(path: "shoot")
        for index in 0..<65 { _ = try picture(directory.appending(path: String(format: "%03d.png", index))) }
        let outside = try picture(temporary.url.appending(path: "outside.png"), red: 0.2)
        let replaced = directory.appending(path: "064.png")
        let catalog = try CullingSourceCatalog(url: temporary.url.appending(path: "catalog.json"))
        let updates = Updates()
        try await catalog.open([directory]) { update in
            await updates.add(update)
            if update.completed == 64 {
                try FileManager.default.removeItem(at: replaced)
                try FileManager.default.createSymbolicLink(at: replaced, withDestinationURL: outside)
            }
        }
        let imported = await catalog.assets()
        let emitted = await updates.values
        XCTAssertEqual(imported.count, 64)
        XCTAssertFalse(imported.contains { $0.standardizedPath == replaced.path || $0.standardizedPath == outside.path })
        XCTAssertEqual(emitted.map { $0.assets.count }, [64, 0])
        XCTAssertFalse(emitted.last?.issues.isEmpty ?? true)
    }

    func testUnreadableMediaReportsAnIssueAndDeletedSourceCannotBeAuthorizedFromCache() async throws {
        let temporary = try TestDirectory()
        let directory = temporary.url.appending(path: "shoot")
        let readable = try picture(directory.appending(path: "valid.png"))
        try Data("not an image".utf8).write(to: directory.appending(path: "broken.png"))
        let catalog = try CullingSourceCatalog(url: temporary.url.appending(path: "catalog.json"))
        let updates = Updates()
        try await catalog.open([directory]) { await updates.add($0) }
        let imported = await catalog.assets()
        let emitted = await updates.values
        XCTAssertEqual(imported.map(\.standardizedPath), [readable.path])
        XCTAssertFalse(emitted.flatMap(\.issues).isEmpty)
        _ = try await catalog.authorizedSource(assetID: imported[0].id)
        try FileManager.default.removeItem(at: readable)
        do { _ = try await catalog.authorizedSource(assetID: imported[0].id); XCTFail("A cached bookmark does not make a missing file readable") }
        catch { }
        let retained = await catalog.assets()
        XCTAssertEqual(retained, imported)
    }

    func testUnknownCatalogVersionIsNotOverwritten() throws {
        let temporary = try TestDirectory()
        let url = temporary.url.appending(path: "catalog.json")
        let bytes = Data(#"{"version":99,"roots":[],"assets":[]}"#.utf8)
        try bytes.write(to: url)
        XCTAssertThrowsError(try CullingSourceCatalog(url: url))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    @discardableResult
    private func picture(_ url: URL, red: CGFloat = 0.8) throws -> URL {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let context = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8,
            bytesPerRow: 32, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.6, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        let image = try XCTUnwrap(context.makeImage())
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url.standardizedFileURL.resolvingSymlinksInPath()
    }

    private func knownAsset(id: String, url: URL) -> MediaAssetRecord {
        MediaAssetRecord(id: id, rootID: "library-root", relativePath: url.lastPathComponent,
            standardizedPath: url.path, fileSize: 1, modificationDate: .distantPast, durationMS: 1_000,
            videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "previous",
            status: .ready, errorMessage: nil, firstSeenAt: .distantPast, lastSeenAt: .distantPast, mediaKind: .image)
    }

    private actor Updates {
        var values: [CullingSourceCatalog.Update] = []
        var committedCounts: [Int] = []
        func add(_ value: CullingSourceCatalog.Update, committed: Int? = nil) {
            values.append(value)
            if let committed { committedCounts.append(committed) }
        }
    }

    private final class TestDirectory {
        let url = FileManager.default.temporaryDirectory.appending(path: "CullingSourceCatalogTests-\(UUID().uuidString)")
            .standardizedFileURL.resolvingSymlinksInPath()
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }
}
