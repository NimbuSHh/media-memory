import Foundation
@testable import MediaMemoryCore
import XCTest

final class ScanIdentityTests: XCTestCase {
    func testRenameSwapsAndCyclesPreserveAssetIDsAndCommittedEvidence() async throws {
        for count in [2, 3] {
            let fixture = try await Fixture.make()
            defer { fixture.removeFiles() }
            let names = Array(["a.mp4", "b.mp4", "c.mp4"].prefix(count))
            let initial = names.enumerated().map {
                fixture.asset(path: $0.element, identity: "file-\($0.offset)", content: "content-\($0.offset)")
            }
            try await fixture.database.applyScan(rootID: fixture.rootID, result: fixture.result(initial))
            let before = try await fixture.database.mediaAssets()
            let segments = try await fixture.commitLegacyEvidence()
            let moved = names.indices.reversed().map {
                fixture.asset(path: names[($0 + 1) % count], identity: "file-\($0)", content: "content-\($0)")
            }

            try await fixture.database.applyScan(rootID: fixture.rootID, result: fixture.result(moved))

            let after = try await fixture.database.mediaAssets()
            XCTAssertEqual(after.count, count)
            for index in names.indices {
                let original = try XCTUnwrap(before.first { $0.relativePath == names[index] })
                let renamed = try XCTUnwrap(after.first { $0.relativePath == names[(index + 1) % count] })
                XCTAssertEqual(renamed.id, original.id)
                try await fixture.assertEvidence(asset: renamed, segmentID: XCTUnwrap(segments[original.id]))
            }
            let matches = try await fixture.database.literalSearch(query: "retained-evidence")
            XCTAssertEqual(matches.count, count)
        }
    }

    func testRefreshNewHardLinkDoesNotConsumeUnchangedAssetIdentity() async throws {
        for authoritative in [true, false] {
            let fixture = try await Fixture.make()
            defer { fixture.removeFiles() }
            let initial = fixture.asset(path: "a.mp4", identity: "shared-inode", content: "same-content")
            try await fixture.database.applyScan(rootID: fixture.rootID, result: fixture.result([initial]))
            let before = try await fixture.database.mediaAssets()
            let original = try XCTUnwrap(before.first)
            let segments = try await fixture.commitLegacyEvidence()
            let hardLink = fixture.asset(path: "b.mp4", identity: "shared-inode", content: "same-content")

            try await fixture.database.applyScanRefresh(
                rootID: fixture.rootID,
                unchangedRelativePaths: ["a.mp4"],
                probed: fixture.result([hardLink]),
                isAuthoritative: authoritative
            )

            let after = try await fixture.database.mediaAssets()
            XCTAssertEqual(after.map(\.relativePath), ["a.mp4", "b.mp4"])
            let unchanged = try XCTUnwrap(after.first { $0.relativePath == "a.mp4" })
            let added = try XCTUnwrap(after.first { $0.relativePath == "b.mp4" })
            XCTAssertEqual(unchanged.id, original.id)
            XCTAssertNotEqual(added.id, original.id)
            try await fixture.assertEvidence(asset: unchanged, segmentID: XCTUnwrap(segments[original.id]))
            let addedSegments = try await fixture.database.segments(assetID: added.id)
            XCTAssertTrue(addedSegments.isEmpty)
        }
    }

    func testNewFileAtOldPathCannotStealMovedFileIdentityInEitherInputOrder() async throws {
        for newIdentifier: String? in ["new-file", nil] {
            for reverseInput in [false, true] {
                let fixture = try await Fixture.make()
                defer { fixture.removeFiles() }
                let initial = fixture.asset(path: "a.mp4", identity: "old-file", content: "old-content")
                try await fixture.database.applyScan(rootID: fixture.rootID, result: fixture.result([initial]))
                let before = try await fixture.database.mediaAssets()
                let original = try XCTUnwrap(before.first)
                let segments = try await fixture.commitLegacyEvidence()
                var candidates = [
                    fixture.asset(path: "a.mp4", identity: newIdentifier, content: "new-content"),
                    fixture.asset(path: "c.mp4", identity: "old-file", content: "old-content")
                ]
                if reverseInput { candidates.reverse() }

                try await fixture.database.applyScan(rootID: fixture.rootID, result: fixture.result(candidates))

                let after = try await fixture.database.mediaAssets()
                XCTAssertEqual(after.map(\.relativePath), ["a.mp4", "c.mp4"])
                let moved = try XCTUnwrap(after.first { $0.relativePath == "c.mp4" })
                let added = try XCTUnwrap(after.first { $0.relativePath == "a.mp4" })
                XCTAssertEqual(moved.id, original.id)
                XCTAssertNotEqual(added.id, original.id)
                try await fixture.assertEvidence(asset: moved, segmentID: XCTUnwrap(segments[original.id]))
            }
        }
    }

    private struct Fixture {
        let directory: URL
        let database: MediaDatabase
        let rootID: String

        static func make() async throws -> Fixture {
            let directory = FileManager.default.temporaryDirectory
                .appending(path: "media-memory-scan-identity-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try MediaDatabase(url: directory.appending(path: "test.sqlite"))
            let root = try await database.addLibraryRoot(path: directory.path, bookmark: Data([1]))
            return Fixture(directory: directory, database: database, rootID: root.id)
        }

        func removeFiles() { try? FileManager.default.removeItem(at: directory) }

        func asset(path: String, identity: String?, content: String) -> ScannedMediaAsset {
            ScannedMediaAsset(
                relativePath: path,
                standardizedPath: directory.appending(path: path).path,
                fileIdentifier: identity,
                fileSize: 1_024,
                modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                durationMS: 10_000,
                videoTrackCount: 1,
                audioTrackCount: 1,
                isPlayable: true,
                fingerprint: content,
                status: .ready,
                errorMessage: nil
            )
        }

        func result(_ assets: [ScannedMediaAsset]) -> MediaScanResult {
            MediaScanResult(assets: assets, unstableFileCount: 0, skippedFileCount: 0, errors: [])
        }

        func commitLegacyEvidence() async throws -> [String: String] {
            try await database.seedLegacySegmentsForTesting()
            try await database.reconcileIndexJobs(embeddingModelID: "test-embedding", inputVersion: "test-v1")
            let assets = try await database.mediaAssets()
            var segments: [String: String] = [:]
            for asset in assets {
                let claim = try await database.claimNextIndexJob(restrictToAssetID: asset.id)
                guard case let .target(target) = claim else {
                    return try XCTUnwrap(nil, "每个测试素材应有可提交的旧版证据任务")
                }
                try await database.commitIndexOutput(
                    claim: target.job.claimToken,
                    segmentID: target.segment.id,
                    output: SegmentIndexOutput(
                        sourceFingerprint: target.asset.fingerprint,
                        transcripts: [TranscriptSentenceDraft(
                            text: "retained-evidence \(target.asset.fingerprint)",
                            language: "en", startMS: 0, endMS: 1_000, timingSource: "asr_block"
                        )],
                        ocr: [], frames: [],
                        embedding: EmbeddingVector(values: [1, 0], norm: 1),
                        asrModelID: "test-asr", alignerModelID: "test-aligner",
                        embeddingModelID: "test-embedding", runtimeVersion: "test"
                    ),
                    inputVersion: "test-v1"
                )
                segments[target.asset.id] = target.segment.id
            }
            return segments
        }

        func assertEvidence(
            asset: MediaAssetRecord,
            segmentID: String,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async throws {
            let segments = try await database.segments(assetID: asset.id)
            XCTAssertEqual(segments.map(\.id), [segmentID], file: file, line: line)
            let context = try await database.searchContext(segmentID: segmentID)
            XCTAssertEqual(context?.asset.id, asset.id, file: file, line: line)
            XCTAssertEqual(context?.asset.relativePath, asset.relativePath, file: file, line: line)
            XCTAssertEqual(context?.evidence.map(\.text), ["retained-evidence \(asset.fingerprint)"], file: file, line: line)
        }
    }
}
