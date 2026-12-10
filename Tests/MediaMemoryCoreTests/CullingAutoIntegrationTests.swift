import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import MediaMemoryCore
import XCTest

/// Explicit opt-in: inputs, settings, and outputs belong to a separate test
/// directory. This test never opens or writes the user's culling database.
final class CullingAutoIntegrationTests: XCTestCase, @unchecked Sendable {
    func testLocalBatchedCullingOnExplicitInputs() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_BATCH_INPUT"] else {
            throw XCTSkip("Explicit batch validation inputs are required")
        }
        let root = URL(fileURLWithPath: directory)
        let snapshots = try JSONDecoder().decode([CullingAssetSnapshot].self,
            from: Data(contentsOf: root.appending(path: "inputs.json")))
        let config = try ModelConfigurationStore.load()
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let analyzer = CullingAutoAnalyzer(endpoint: config.description, apiKey: credentials.description)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        var suggestions: [CullingSuggestion] = []
        var seconds: [Double] = []
        for start in stride(from: 0, to: snapshots.count, by: CullingAutoAnalyzer.photoBatchSize) {
            let inputs = snapshots[start..<min(snapshots.count, start + CullingAutoAnalyzer.photoBatchSize)].map {
                CullingAnalysisInput(asset: $0.mediaAsset, url: URL(fileURLWithPath: $0.mediaAsset.standardizedPath))
            }
            let before = try inputs.map { try FileFingerprint.snapshot(for: $0.url) }
            let began = Date()
            let results = try await analyzer.analyzePhotos(inputs, purpose: "旅行摄影作品筛选")
            let elapsed = Date().timeIntervalSince(began); seconds.append(elapsed)
            XCTAssertEqual(results.count, inputs.count)
            for (index, input) in inputs.enumerated() {
                XCTAssertEqual(try FileFingerprint.snapshot(for: input.url), before[index])
                let result = try XCTUnwrap(results.first { $0.assetID == input.asset.id })
                XCTAssertNil(result.failure)
                let suggestion = try XCTUnwrap(result.suggestion)
                XCTAssertEqual(suggestion.sourceFingerprint, input.asset.fingerprint)
                let report = try XCTUnwrap(suggestion.analysis)
                XCTAssertEqual(report.assessmentMode, "overview")
                XCTAssertEqual(report.score, try CullingScoring.validatedScore(for: report))
                XCTAssertEqual(suggestion.grade, try CullingScoring.grade(for: report.score))
                suggestions.append(suggestion)
            }
            try encoder.encode(suggestions).write(to: root.appending(path: "batch-results.json"), options: .atomic)
            try encoder.encode(seconds).write(to: root.appending(path: "batch-timings.json"), options: .atomic)
            print("Batched culling: \(inputs.count) images, \(String(format: "%.2f", elapsed)) seconds")
        }
    }

    func testLocalAutomaticCullingOnExplicitInputs() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_REAL_INPUT"] else {
            throw XCTSkip("Set MEDIA_MEMORY_CULLING_REAL_INPUT to an explicitly prepared test directory")
        }
        let root = URL(fileURLWithPath: directory)
        var assets = try JSONDecoder().decode([CullingAssetSnapshot].self,
            from: Data(contentsOf: root.appending(path: "inputs.json")))
        let additional = root.appending(path: "additional-paths.json")
        if FileManager.default.fileExists(atPath: additional.path) {
            for path in try JSONDecoder().decode([String].self, from: Data(contentsOf: additional)) {
                let url = URL(fileURLWithPath: path)
                let file = try FileFingerprint.snapshot(for: url)
                let media = try await MediaProbe.inspect(url: url)
                assets.append(CullingAssetSnapshot(MediaAssetRecord(id: UUID().uuidString, rootID: "explicit-test-input",
                    relativePath: url.lastPathComponent, standardizedPath: url.path, fileSize: file.fileSize,
                    modificationDate: file.modificationDate, durationMS: media.durationMS,
                    videoTrackCount: media.videoTrackCount, audioTrackCount: media.audioTrackCount,
                    isPlayable: media.isPlayable, fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: file),
                    status: .ready, errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: media.mediaKind,
                    pixelWidth: media.pixelWidth, pixelHeight: media.pixelHeight)))
            }
        }
        let configuration = try ModelConfigurationStore.load()
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let analyzer = CullingAutoAnalyzer(endpoint: configuration.description, apiKey: credentials.description)
        var output: [CullingSuggestion] = []
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for (index, snapshot) in assets.enumerated() {
            let asset = snapshot.mediaAsset
            let url = URL(fileURLWithPath: asset.standardizedPath)
            let before = try FileFingerprint.snapshot(for: url)
            let start = Date()
            let suggestion = try await analyzer.analyze(asset: asset, url: url, purpose: "")
            XCTAssertEqual(try FileFingerprint.snapshot(for: url), before)
            XCTAssertEqual(suggestion.sourceFingerprint, asset.fingerprint)
            XCTAssertNotNil(suggestion.grade)
            XCTAssertNotNil(suggestion.analysis)
            output.append(suggestion)
            try encoder.encode(output).write(to: root.appending(path: "results.json"), options: .atomic)
            let preview = try await CullingMediaInspector.shared.photoPreview(asset: asset, url: url, maximumPixelSize: 900)
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(
                root.appending(path: "sample-\(index + 1).jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, preview.image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            print("Culling sample \(index + 1): grade=\(suggestion.grade ?? 0), issues=\(suggestion.analysis?.issues.count ?? 0), seconds=\(Int(Date().timeIntervalSince(start)))")
        }
    }
}
