import CryptoKit
import Darwin
import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingExporterTests: XCTestCase, @unchecked Sendable {
    func testPublishedSelectionUsesOnlyVerifiedCardBlocksAndSurvivesRemoval() async throws {
        let fixture = try ExportTestDirectory()
        let bytes = Data(repeating: 0x34, count: 4_194_321)
        let cache = LocalSourceCache(workRoot: fixture.url, minimumFreeBytes: 0, rangeReads: true)
        for mode in ["attached", "changed", "removed", "replaced", "destinationChanged"] {
            let input = try source(in: fixture, root: mode, relative: "clip.mp4", bytes: bytes, kind: .video)
            let package = try await CullingExporter(sourceCache: cache).export(
                sources: [input], to: fixture.output, batchName: mode)
            let entry = try XCTUnwrap(readManifest(package).entries.first)
            let output = package.appending(path: entry.outputRelativePath)
            var expected = bytes
            if mode == "removed" { try FileManager.default.removeItem(at: input.url) }
            if mode == "replaced" { try bytes.write(to: input.url, options: .atomic) }
            if mode == "changed" || mode == "destinationChanged" {
                let file = mode == "changed" ? input.url : output
                let handle = try FileHandle(forWritingTo: file)
                try handle.seek(toOffset: 2_000_000)
                try handle.write(contentsOf: Data([0x77]))
                try handle.close()
                if mode == "destinationChanged" { expected[2_000_000] = 0x77 }
            }
            let snap = try FileFingerprint.snapshot(for: output)
            let asset = MediaAssetRecord(id: UUID().uuidString, rootID: "library",
                relativePath: entry.outputRelativePath, standardizedPath: output.path,
                fileSize: snap.fileSize, modificationDate: snap.modificationDate, durationMS: 10_000,
                videoTrackCount: 1, audioTrackCount: 1, isPlayable: true,
                fingerprint: try FileFingerprint.lightFingerprint(for: output, snapshot: snap),
                status: .ready, errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date())
            let reads = try await cache.withMedia(for: asset) { input in
                let ranges = try XCTUnwrap(input.ranges)
                try await ranges.complete()
                return ranges.reads
            }
            let cached = try await cache.localURL(for: asset)
            XCTAssertEqual(try Data(contentsOf: cached), expected, mode)
            XCTAssertEqual(reads.source + reads.original, snap.fileSize)
            switch mode {
            case "attached": XCTAssertEqual(reads.source, 0)
            case "changed":
                XCTAssertGreaterThan(reads.original, 0)
                XCTAssertGreaterThan(reads.source, 0)
            default: XCTAssertEqual(reads.original, 0)
            }
            try await cache.removeAll()
            XCTAssertFalse(FileManager.default.fileExists(atPath: cached.path))
            XCTAssertEqual(try Data(contentsOf: output), expected)
        }
    }

    func testFrozenSelectionExportsOriginalDecisionAndProvenance() async throws {
        let fixture = try ExportTestDirectory()
        let source = try source(in: fixture, root: "Frozen", relative: "a.jpg", bytes: Data("freeze-original".utf8), grade: 4)
        let context = CullingExportSelectionContext(source: "explicitManual", manualRevision: 7,
            manualDecisionOrigin: "acceptedSuggestion", groupRevision: "2", scopeRevision: "scope-v1",
            comparisonSummary: "另有不同瞬间", evidenceIDs: ["request-a", "request-b"], alternativeIDs: ["not-copied"], unresolved: true)
        let snapshot = CullingExportSnapshot(batchID: "batch", batchName: "Frozen", items: [source.item], allItems: [source.item],
            contexts: [source.item.id: context], manualRevisions: [source.item.id: 7], constraintRevision: "3",
            evaluationRevision: "eval-1", mode: "selected")
        var changed = source.item
        changed.suggestion = CullingSuggestion(sourceFingerprint: changed.asset.fingerprint, grade: 1, reason: "later", method: "test")
        XCTAssertFalse(snapshot.hasHumanOrSourceChanges(items: [changed], manualRevisions: [changed.id: 7], constraintRevision: "3"))
        let result = try await CullingExporter().export(sources: [.init(item: snapshot.items[0], url: source.url, selectionContext: context)],
            to: fixture.output, batchName: snapshot.batchName, snapshot: snapshot.metadata)
        let manifest = try readManifest(result)
        XCTAssertEqual(manifest.snapshot?.snapshotID, snapshot.id)
        XCTAssertEqual(manifest.selectionPolicy, "selected")
        XCTAssertEqual(manifest.entries[0].selection, context)
        XCTAssertEqual(manifest.entries[0].grade, 4)
        XCTAssertNil(manifest.entries[0].automaticSuggestion)
        XCTAssertEqual(try Data(contentsOf: result.appendingPathComponent(manifest.entries[0].outputRelativePath)), Data("freeze-original".utf8))
        XCTAssertFalse(allFiles(in: result).contains { $0.lastPathComponent == "not-copied" })
        let rows = parseCSV(try String(contentsOf: result.appendingPathComponent("selection.csv"), encoding: .utf8))
        let sourceColumn = try XCTUnwrap(rows[0].firstIndex(of: "selection_source"))
        XCTAssertEqual(rows[1][sourceColumn], "explicitManual")
        XCTAssertEqual(rows[0].count, rows[1].count)
    }

    func testFrozenExportRequiresRefreshAfterHumanOrSourceChanges() throws {
        let fixture = try ExportTestDirectory()
        let source = try source(in: fixture, root: "Frozen", relative: "a.jpg", bytes: Data("source".utf8), grade: 4)
        let snapshot = CullingExportSnapshot(batchID: "batch", batchName: "Frozen", items: [source.item], allItems: [source.item],
            contexts: [:], manualRevisions: [source.item.id: 2], constraintRevision: "0", evaluationRevision: "e", mode: "selected")
        XCTAssertFalse(snapshot.hasHumanOrSourceChanges(items: [source.item], manualRevisions: [source.item.id: 2], constraintRevision: "0"))
        XCTAssertTrue(snapshot.hasHumanOrSourceChanges(items: [source.item], manualRevisions: [source.item.id: 3], constraintRevision: "0"))
        var revised = source.item; revised.annotation.revision += 1
        XCTAssertTrue(snapshot.hasHumanOrSourceChanges(items: [revised], manualRevisions: [source.item.id: 2], constraintRevision: "0"))
        revised = source.item; revised.asset.fingerprint = "new"
        XCTAssertTrue(snapshot.hasHumanOrSourceChanges(items: [revised], manualRevisions: [source.item.id: 2], constraintRevision: "0"))
    }

    func testCopiesSameNamesFromDifferentRootsAndPreservesHierarchy() async throws {
        let fixture = try ExportTestDirectory()
        let first = try source(in: fixture, root: "Shoot A", relative: "day1/C001.jpg", rootID: "root-a", bytes: Data("first-original".utf8), grade: 5)
        let second = try source(in: fixture, root: "Shoot A", relative: "day2/C001.jpg", rootID: "root-a", bytes: Data("second-original".utf8), grade: 3)
        let third = try source(in: fixture, root: "Shoot B", relative: "C001.jpg", rootID: "root-b", bytes: Data("third-original".utf8), grade: 4)
        let result = try await CullingExporter().export(sources: [first, second, third], to: fixture.output, batchName: "Wedding")
        let manifest = try readManifest(result)
        XCTAssertEqual(manifest.status, "complete")
        XCTAssertEqual(manifest.entries.map(\.outputRelativePath), [
            "originals/01-Shoot A/day1/C001.jpg", "originals/01-Shoot A/day2/C001.jpg", "originals/02-Shoot B/C001.jpg"
        ])
        for (input, entry) in zip([first, second, third], manifest.entries) {
            let copy = result.appendingPathComponent(entry.outputRelativePath)
            let originalBytes = try Data(contentsOf: input.url)
            XCTAssertEqual(try Data(contentsOf: copy), originalBytes)
            XCTAssertEqual(entry.sourceSHA256, sha256(originalBytes))
            XCTAssertEqual(entry.sourceSHA256, entry.copySHA256)
            XCTAssertEqual(entry.byteCount, Int64(originalBytes.count))
            let values = try copy.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            XCTAssertEqual(values.isRegularFile, true)
            XCTAssertNotEqual(values.isSymbolicLink, true)
            XCTAssertEqual(entry.status, "copied")
            XCTAssertNil(entry.error)
        }
    }

    func testExportPreservesAutomaticReportAndManualOverrideProvenance() async throws {
        let fixture = try ExportTestDirectory()
        let original = try source(in: fixture, root: "Shoot", relative: "photo.jpg", bytes: Data("original".utf8), grade: 4)
        var item = original.item
        item.suggestion = CullingSuggestion(sourceFingerprint: item.asset.fingerprint, grade: 2,
            reason: "主体疑似失焦", method: "local-test", analysis: CullingAutoReport(score: 2.1, confidence: 0.7,
                issues: [CullingIssue(code: "focus", title: "疑似失焦", detail: "局部细节较软", severity: "warning", confidence: 0.6)],
                strengths: [], ranges: [], reviewRecommended: true, coverage: "测试证据", engineVersion: "test",
                dimensionScores: [1.5, 2, 2, 2.5, 2.5], scoringVersion: CullingScoring.version))
        let result = try await CullingExporter().export(sources: [CullingExportSource(item: item, url: original.url)],
            to: fixture.output, batchName: "Mixed")
        let manifest = try readManifest(result)
        XCTAssertEqual(manifest.schemaVersion, 4)
        XCTAssertEqual(manifest.entries[0].automaticSuggestion?.analysis?.score, 2.1)
        XCTAssertEqual(manifest.entries[0].automaticSuggestion?.analysis?.scoringVersion, CullingScoring.version)
        XCTAssertEqual(manifest.entries[0].grade, 4)
        XCTAssertEqual(manifest.entries[0].gradeSource, "manual")
        XCTAssertEqual(manifest.entries[0].automaticSuggestion?.grade, 2)
        XCTAssertEqual(manifest.entries[0].automaticSuggestion?.analysis?.issues.first?.code, "focus")
        let rows = parseCSV(try String(contentsOf: result.appendingPathComponent("selection.csv"), encoding: .utf8))
        let column = try XCTUnwrap(rows[0].firstIndex(of: "grade_source"))
        XCTAssertEqual(rows[1][column], "manual")
    }

    func testPartialUnratedSelectionExportsWithoutImplicitCompanions() async throws {
        let fixture = try ExportTestDirectory()
        let raw = try source(in: fixture, root: "Shoot", relative: "photo.dng", bytes: Data("selected-raw-bytes".utf8))
        let jpeg = try source(in: fixture, root: "Shoot", relative: "photo.jpg", bytes: Data("unselected-jpeg".utf8), grade: 5)
        let sidecar = raw.url.deletingPathExtension().appendingPathExtension("xmp")
        let sidecarBytes = Data("existing develop settings".utf8)
        try sidecarBytes.write(to: sidecar)
        let result = try await CullingExporter().export(sources: [raw], to: fixture.output, batchName: "Partial")
        let manifest = try readManifest(result)
        XCTAssertEqual(manifest.entries.count, 1)
        XCTAssertNil(manifest.entries[0].grade)
        XCTAssertFalse(manifest.entries[0].isReviewed)
        XCTAssertTrue(manifest.entries[0].outputRelativePath.hasSuffix("photo.dng"))
        XCTAssertFalse(allFiles(in: result).contains { $0.pathExtension == "jpg" || $0.pathExtension == "xmp" })
        XCTAssertEqual(try Data(contentsOf: jpeg.url), Data("unselected-jpeg".utf8))
        XCTAssertEqual(try Data(contentsOf: sidecar), sidecarBytes)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: result.appendingPathComponent("selection.json"))) as? [String: Any])
        let entry = try XCTUnwrap((json["entries"] as? [[String: Any]])?.first)
        XCTAssertTrue(entry["grade"] is NSNull)
        XCTAssertTrue(entry["error"] is NSNull)
    }

    func testVideoHandoffContainsWholeFileAndAllCurrentRanges() async throws {
        let fixture = try ExportTestDirectory()
        let bytes = Data((0..<2_000).map { UInt8($0 % 251) })
        let video = try source(in: fixture, root: "Camera A", relative: "clip.mov", bytes: bytes, grade: 4, kind: .video)
        let fingerprint = video.item.asset.fingerprint
        var videoItem = video.item
        videoItem.annotation.ranges = [
            CullingRange(startMS: 1_000, endMS: 2_500, use: .visual, sourceFingerprint: fingerprint),
            CullingRange(startMS: 6_000, endMS: 8_000, use: .audio, sourceFingerprint: fingerprint),
            CullingRange(startMS: 0, endMS: 500, use: .both, sourceFingerprint: "old-version")
        ]
        let result = try await CullingExporter().export(sources: [CullingExportSource(item: videoItem, url: video.url)], to: fixture.output, batchName: "Video")
        let manifest = try readManifest(result)
        let entry = try XCTUnwrap(manifest.entries.first)
        XCTAssertEqual(entry.copyKind, "whole-video-original")
        XCTAssertEqual(entry.durationMS, 10_000)
        XCTAssertEqual(manifest.rangeTimeUnit, "milliseconds-from-start")
        XCTAssertEqual(entry.ranges.map(\.startMS), [1_000, 6_000])
        XCTAssertEqual(entry.ranges.map(\.endMS), [2_500, 8_000])
        XCTAssertEqual(entry.ranges.map(\.use), [.visual, .audio])
        XCTAssertEqual(try Data(contentsOf: result.appendingPathComponent(entry.outputRelativePath)), bytes)
        let rows = parseCSV(try String(contentsOf: result.appendingPathComponent("selection.csv"), encoding: .utf8))
        let rangesColumn = try XCTUnwrap(rows[0].firstIndex(of: "ranges_ms_json"))
        let ranges = try JSONDecoder().decode([CullingRange].self, from: Data(rows[1][rangesColumn].utf8))
        XCTAssertEqual(ranges, entry.ranges)
    }

    func testFailureAfterEarlierCopyLeavesNoPartialPackage() async throws {
        let fixture = try ExportTestDirectory()
        let good = try source(in: fixture, root: "Shoot", relative: "good.jpg", bytes: Data("good".utf8))
        let changed = try source(in: fixture, root: "Shoot", relative: "changed.jpg", bytes: Data("before".utf8))
        try Data("after!".utf8).write(to: changed.url)
        let existing = fixture.output.appendingPathComponent("keep.txt")
        try Data("user-owned".utf8).write(to: existing)
        do {
            _ = try await CullingExporter().export(sources: [good, changed], to: fixture.output, batchName: "Failed")
            XCTFail("A stale source must fail the entire package")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("changed.jpg"))
        }
        XCTAssertEqual(try names(in: fixture.output), ["keep.txt"])
        XCTAssertEqual(try Data(contentsOf: existing), Data("user-owned".utf8))
        XCTAssertEqual(try Data(contentsOf: good.url), Data("good".utf8))
    }

    func testExistingDestinationFilesAndEarlierExportsAreNeverOverwritten() async throws {
        let fixture = try ExportTestDirectory()
        let original = try source(in: fixture, root: "Shoot", relative: "photo.jpg", bytes: Data("original".utf8))
        let existing = fixture.output.appendingPathComponent("selection.json")
        try Data("existing document".utf8).write(to: existing)
        let exporter = CullingExporter()
        let first = try await exporter.export(sources: [original], to: fixture.output, batchName: "../Same/Name")
        let firstManifest = try Data(contentsOf: first.appendingPathComponent("selection.json"))
        let second = try await exporter.export(sources: [original], to: fixture.output, batchName: "../Same/Name")
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first.deletingLastPathComponent().standardizedFileURL, fixture.output.standardizedFileURL)
        XCTAssertEqual(second.deletingLastPathComponent().standardizedFileURL, fixture.output.standardizedFileURL)
        XCTAssertEqual(try Data(contentsOf: existing), Data("existing document".utf8))
        XCTAssertEqual(try Data(contentsOf: first.appendingPathComponent("selection.json")), firstManifest)
        XCTAssertEqual(try names(in: fixture.output).count, 3)
    }

    func testTraversalAndDuplicateOutputPathsAreRejectedBeforeWriting() async throws {
        let fixture = try ExportTestDirectory()
        let original = try source(in: fixture, root: "Shoot", relative: "photo.jpg", bytes: Data("original".utf8))
        let exporter = CullingExporter()
        for path in ["../escape.jpg", "/escape.jpg", "sub/../../escape.jpg", "sub//photo.jpg", "sub\\..\\escape.jpg", "nul\0.jpg"] {
            var item = original.item
            item.asset.relativePath = path
            do {
                _ = try await exporter.export(sources: [CullingExportSource(item: item, url: original.url)], to: fixture.output, batchName: "Unsafe")
                XCTFail("Accepted unsafe relative path")
            } catch CullingExportError.invalidRelativePath { }
            catch { XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(try names(in: fixture.output).isEmpty)
        }
        do {
            _ = try await exporter.export(sources: [original, original], to: fixture.output, batchName: "Duplicate")
            XCTFail("Duplicate output must be rejected rather than overwritten")
        } catch CullingExportError.duplicateOutputPath { }
        XCTAssertTrue(try names(in: fixture.output).isEmpty)
    }

    func testCSVQuotesUntrustedNamesAndRetainsNumericRejectGrade() async throws {
        let fixture = try ExportTestDirectory()
        let relative = "select,\"frame\n01.jpg"
        let original = try source(in: fixture, root: "Shoot", relative: relative, rootID: "=SUM(1,1)", bytes: Data("bytes".utf8), grade: -1)
        let result = try await CullingExporter().export(sources: [original], to: fixture.output, batchName: "CSV")
        let rows = parseCSV(try String(contentsOf: result.appendingPathComponent("selection.csv"), encoding: .utf8))
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows[0].count, rows[1].count)
        func cell(_ name: String) throws -> String { rows[1][try XCTUnwrap(rows[0].firstIndex(of: name))] }
        XCTAssertEqual(try cell("source_relative_path"), relative)
        XCTAssertEqual(try cell("source_path"), original.url.path)
        XCTAssertEqual(try cell("root_id"), "'=SUM(1,1)")
        XCTAssertEqual(try cell("grade"), "-1")
        XCTAssertEqual(try readManifest(result).entries[0].rootID, "=SUM(1,1)")
    }

    func testCancellationRemovesOnlyThisRunsTemporaryDirectory() async throws {
        let fixture = try ExportTestDirectory()
        let original = try source(in: fixture, root: "Shoot", relative: "large.mov", bytes: Data(repeating: 0x5a, count: 32 * 1_024 * 1_024), kind: .video)
        let unrelated = fixture.output.appendingPathComponent(".media-memory-export-unrelated")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try Data("keep".utf8).write(to: unrelated.appendingPathComponent("keep.txt"))
        let destination = fixture.output
        let task = Task { try await CullingExporter().export(sources: [original], to: destination, batchName: "Cancelled") }
        let stage = try await waitForStage(in: fixture.output, excluding: unrelated.lastPathComponent)
        XCTAssertNotNil(stage)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancellation before publishing must not return a complete package")
        } catch is CancellationError { }
        XCTAssertEqual(try names(in: fixture.output), [unrelated.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: unrelated.appendingPathComponent("keep.txt")), Data("keep".utf8))
        XCTAssertEqual(try FileFingerprint.snapshot(for: original.url).fileSize, original.item.asset.fileSize)
    }

    func testMiddleByteChangeDuringCopyCannotPassWithOnlySampledFingerprint() async throws {
        let fixture = try ExportTestDirectory()
        let original = try source(in: fixture, root: "Shoot", relative: "large.mov", bytes: Data(repeating: 0x5a, count: 32 * 1_024 * 1_024), kind: .video)
        let destination = fixture.output
        var originalMetadata = stat()
        XCTAssertEqual(lstat(original.url.path, &originalMetadata), 0)
        let task = Task { try await CullingExporter().export(sources: [original], to: destination, batchName: "Changed") }
        let observedStage = try await waitForStage(in: fixture.output)
        let stage = try XCTUnwrap(observedStage)
        let copy = stage.appendingPathComponent("originals/01-Shoot/large.mov")
        var observedCopy = false
        for _ in 0..<1_000 {
            if let snapshot = try? FileFingerprint.snapshot(for: copy), snapshot.fileSize >= 2 * 1_024 * 1_024 {
                observedCopy = true
                break
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        XCTAssertTrue(observedCopy)
        let handle = try FileHandle(forWritingTo: original.url)
        try handle.seek(toOffset: 1_024 * 1_024)
        try handle.write(contentsOf: Data([0xa5]))
        // Preserve the original nanoseconds exactly; converting via Date can
        // round them and would accidentally exercise only the metadata check.
        var times = [originalMetadata.st_atimespec, originalMetadata.st_mtimespec]
        XCTAssertEqual(futimens(handle.fileDescriptor, &times), 0)
        try handle.close()
        let snapshot = try FileFingerprint.snapshot(for: original.url)
        XCTAssertEqual(try FileFingerprint.lightFingerprint(for: original.url, snapshot: snapshot), original.item.asset.fingerprint,
                       "The mutation must be outside the sampled fingerprint")
        do {
            _ = try await task.value
            XCTFail("A changed middle byte must not pass full-file copy verification")
        } catch {
            // A concurrent metadata snapshot may catch the write before its
            // timestamp is restored; otherwise the full digest must catch it.
            XCTAssertTrue(error.localizedDescription.contains("复制后的文件与原片不一致") || error.localizedDescription.contains("发生变化"), error.localizedDescription)
        }
        XCTAssertTrue(try names(in: fixture.output).isEmpty)
    }

    func testSymlinkSourceCannotProduceASymlinkHandoff() async throws {
        let fixture = try ExportTestDirectory()
        let original = try source(in: fixture, root: "Shoot", relative: "photo.jpg", bytes: Data("keep original".utf8))
        let real = original.url.deletingLastPathComponent().appendingPathComponent("real.jpg")
        try FileManager.default.moveItem(at: original.url, to: real)
        try FileManager.default.createSymbolicLink(at: original.url, withDestinationURL: real)
        do {
            _ = try await CullingExporter().export(sources: [original], to: fixture.output, batchName: "Symlink")
            XCTFail("A replaced symlink source must be rejected")
        } catch { }
        XCTAssertTrue(try names(in: fixture.output).isEmpty)
        XCTAssertEqual(try Data(contentsOf: real), Data("keep original".utf8))
        XCTAssertEqual(try original.url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink, true)
    }

    private func source(in fixture: ExportTestDirectory, root: String, relative: String,
                        rootID: String = "root", bytes: Data, grade: Int? = nil,
                        kind: MediaKind = .image) throws -> CullingExportSource {
        let url = fixture.url.appendingPathComponent(root).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url)
        let snapshot = try FileFingerprint.snapshot(for: url)
        let fingerprint = try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot)
        let asset = MediaAssetRecord(id: UUID().uuidString, rootID: rootID, relativePath: relative,
            standardizedPath: url.standardizedFileURL.path, fileSize: snapshot.fileSize, modificationDate: snapshot.modificationDate,
            durationMS: kind == .video ? 10_000 : 1_000, videoTrackCount: kind == .video ? 1 : 0,
            audioTrackCount: kind == .video ? 1 : 0, isPlayable: true, fingerprint: fingerprint,
            status: .ready, errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: kind)
        let item = CullingItem(asset: CullingAssetSnapshot(asset),
            annotation: CullingAnnotation(grade: grade, sourceFingerprint: fingerprint, revision: 1),
            review: CullingReview(sourceFingerprint: fingerprint, annotationRevision: grade == nil ? nil : 1),
            suggestion: nil, isAvailable: true)
        return CullingExportSource(item: item, url: url)
    }

    private func readManifest(_ result: URL) throws -> CullingExportManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(CullingExportManifest.self, from: Data(contentsOf: result.appendingPathComponent("selection.json")))
    }

    private func names(in directory: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }

    private func allFiles(in directory: URL) -> [URL] {
        (FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL]) ?? []
    }

    private func sha256(_ bytes: Data) -> String { SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() }

    private func waitForStage(in directory: URL, excluding: String = "") async throws -> URL? {
        for _ in 0..<1_000 {
            if let name = try names(in: directory).first(where: { $0.hasPrefix(".media-memory-export-") && $0 != excluding }) {
                return directory.appendingPathComponent(name)
            }
            try await Task.sleep(for: .milliseconds(1))
        }
        return nil
    }

    private func parseCSV(_ text: String) -> [[String]] {
        let bytes = Array(text.utf8)
        var rows: [[String]] = [], row: [String] = [], cell: [UInt8] = []
        var quoted = false, index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == 34 {
                if quoted, index + 1 < bytes.count, bytes[index + 1] == 34 { cell.append(34); index += 1 }
                else { quoted.toggle() }
            } else if !quoted, byte == 44 {
                row.append(String(decoding: cell, as: UTF8.self)); cell = []
            } else if !quoted, byte == 13 || byte == 10 {
                row.append(String(decoding: cell, as: UTF8.self)); cell = []
                rows.append(row); row = []
                if byte == 13, index + 1 < bytes.count, bytes[index + 1] == 10 { index += 1 }
            } else { cell.append(byte) }
            index += 1
        }
        return rows
    }
}

private final class ExportTestDirectory {
    let url: URL
    let output: URL
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("culling-export-tests-\(UUID().uuidString)")
        output = url.appendingPathComponent("Output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
    }
    deinit { try? FileManager.default.removeItem(at: url) }
}
