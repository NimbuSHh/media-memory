import CryptoKit
import Foundation
@testable import MediaMemoryCore
import XCTest

/// Calls exactly the application's overview -> flagged detail pipeline, without
/// opening a culling store. Human labels never enter the inference process.
final class CullingBenchmarkTests: XCTestCase, @unchecked Sendable {
    private struct Input: Codable {
        let benchmarkSHA256: String
        let codeSHA256: String
        let purpose: String
        let items: [Item]
        struct Item: Codable { let id: String; let path: String; let sha256: String }
    }
    private struct Row: Codable {
        let id: String
        var overview: CullingSuggestion?
        var final: CullingSuggestion?
        var failure: String?
        var detailSeconds: Double?
    }
    private struct Output: Codable {
        let benchmarkSHA256: String
        let codeSHA256: String
        let modelID: String
        let engineVersion: String
        let startedAt: Date
        var finishedAt: Date?
        var overviewSeconds: Double = 0
        var rows: [Row]
    }

    func testExplicitBenchmark() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_BENCHMARK"] else {
            throw XCTSkip("Explicit isolated benchmark directory required; see Benchmarks/Culling/README.md")
        }
        let root = URL(fileURLWithPath: directory, isDirectory: true)
        let destination = root.appending(path: "predictions.json")
        guard !FileManager.default.fileExists(atPath: destination.path) else {
            throw NSError(domain: "Benchmark", code: 1, userInfo: [NSLocalizedDescriptionKey: "Use a new run directory; predictions already exist."])
        }
        let input = try JSONDecoder().decode(Input.self, from: Data(contentsOf: root.appending(path: "inputs.json")))
        XCTAssertFalse(input.items.isEmpty)
        XCTAssertEqual(Set(input.items.map(\.id)).count, input.items.count)
        let config = try ModelConfigurationStore.load()
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let analyzer = CullingAutoAnalyzer(endpoint: config.description, apiKey: credentials.description)
        var output = Output(benchmarkSHA256: input.benchmarkSHA256, codeSHA256: input.codeSHA256,
            modelID: config.description.modelID, engineVersion: CullingAutoAnalyzer.engineVersion,
            startedAt: Date(), rows: input.items.map { Row(id: $0.id) })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func save() throws { try encoder.encode(output).write(to: destination, options: .atomic) }
        var inputs: [CullingAnalysisInput] = []
        for item in input.items {
            let url = URL(fileURLWithPath: item.path)
            let hash = SHA256.hash(data: try Data(contentsOf: url)).map { String(format: "%02x", $0) }.joined()
            guard hash == item.sha256 else { throw CocoaError(.fileReadCorruptFile) }
            let file = try FileFingerprint.snapshot(for: url)
            let media = try await MediaProbe.inspect(url: url)
            let asset = MediaAssetRecord(id: item.id, rootID: "isolated-benchmark", relativePath: url.lastPathComponent,
                standardizedPath: url.path, fileSize: file.fileSize, modificationDate: file.modificationDate,
                durationMS: media.durationMS, videoTrackCount: media.videoTrackCount, audioTrackCount: media.audioTrackCount,
                isPlayable: media.isPlayable, fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: file),
                status: .ready, errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: media.mediaKind,
                pixelWidth: media.pixelWidth, pixelHeight: media.pixelHeight)
            inputs.append(CullingAnalysisInput(asset: asset, url: url))
        }
        try save()
        for start in stride(from: 0, to: inputs.count, by: CullingAutoAnalyzer.photoBatchSize) {
            let batch = Array(inputs[start..<min(start + CullingAutoAnalyzer.photoBatchSize, inputs.count)])
            let began = Date()
            do {
                let results = try await analyzer.analyzePhotos(batch, purpose: input.purpose)
                for result in results {
                    guard let i = output.rows.firstIndex(where: { $0.id == result.assetID }) else { continue }
                    output.rows[i].overview = result.suggestion
                    output.rows[i].final = result.suggestion
                    output.rows[i].failure = result.failure
                }
            } catch {
                for i in start..<min(start + batch.count, output.rows.count) { output.rows[i].failure = error.localizedDescription }
                if (error as? CullingAutoAnalysisError)?.isServiceFailure == true { try save(); throw error }
            }
            output.overviewSeconds += Date().timeIntervalSince(began)
            try save()
            print("Benchmark overview: \(min(start + batch.count, inputs.count))/\(inputs.count)")
        }
        for i in inputs.indices {
            guard output.rows[i].overview?.analysis?.issues.contains(where: { $0.code == "detail_review_pending" }) == true else { continue }
            let began = Date()
            do {
                output.rows[i].final = try await analyzer.reviewPhotoDetails(asset: inputs[i].asset, url: inputs[i].url,
                    purpose: input.purpose, previous: output.rows[i].overview!)
            } catch {
                // Keep the app's old suggestion for diagnosis, but never count it as completed.
                output.rows[i].failure = error.localizedDescription
                if (error as? CullingAutoAnalysisError)?.isServiceFailure == true { try save(); throw error }
            }
            output.rows[i].detailSeconds = Date().timeIntervalSince(began)
            try save()
            print("Benchmark detail: \(i + 1)/\(inputs.count)")
        }
        for item in input.items {
            let hash = SHA256.hash(data: try Data(contentsOf: URL(fileURLWithPath: item.path)))
                .map { String(format: "%02x", $0) }.joined()
            XCTAssertEqual(hash, item.sha256, "Benchmark must never modify source images")
        }
        output.finishedAt = Date()
        try save()
        // Accuracy gates live in the independent evaluator, not this transport test.
        XCTAssertTrue(output.rows.allSatisfy { $0.final != nil && $0.failure == nil }, "Incomplete inference; inspect predictions.json")
    }
}
