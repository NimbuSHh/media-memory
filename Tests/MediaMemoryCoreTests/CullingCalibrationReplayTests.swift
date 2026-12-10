import CryptoKit
import Foundation
@testable import MediaMemoryCore
import XCTest

/// Development-only response replay for a scoring change that leaves the v3
/// visual-model requests unchanged. Final holdouts use CullingBenchmarkTests.
final class CullingCalibrationReplayTests: XCTestCase, @unchecked Sendable {
    private struct Input: Decodable {
        let benchmarkSHA256: String; let codeSHA256: String; let purpose: String; let items: [Item]
        struct Item: Decodable { let id: String; let path: String; let sha256: String }
    }
    private struct Row: Codable {
        let id: String
        var overview: CullingSuggestion?
        var final: CullingSuggestion?
        var failure: String?
        var detailSeconds: Double?
    }
    private struct Cache: Decodable {
        let benchmarkSHA256: String; let codeSHA256: String; let modelID: String
        let engineVersion: String; let finishedAt: Date?; let rows: [Row]
    }
    private struct Output: Encodable {
        let benchmarkSHA256: String; let codeSHA256: String; let modelID: String; let engineVersion: String
        let evaluationMode = "development-v3-response-replay"
        let cachedPredictionsSHA256: String; let cachedCodeSHA256: String
        let replayHarnessSHA256: String
        let startedAt = Date()
        var finishedAt: Date?
        var overviewSeconds = 0.0
        var cachedOverviewCount = 0; var cachedDetailCount = 0; var freshDetailCount = 0
        var rows: [Row]
    }

    func testOldReplayIsUnavailableAfterPhotoRubricChanges() {
        XCTAssertNotEqual(hash(Data(CullingPhotoRubric.assessment.utf8)),
                       "3b0dc419bfb77b16c1f6991db8427ac7317f7f461119866dec20edabc48a7a0a")
    }

    func testExplicitDevelopmentReplay() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_CULLING_REPLAY"] else {
            throw XCTSkip("Explicit isolated development replay directory required")
        }
        let root = URL(fileURLWithPath: directory)
        guard hash(Data(CullingPhotoRubric.assessment.utf8)) == "3b0dc419bfb77b16c1f6991db8427ac7317f7f461119866dec20edabc48a7a0a" else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let destination = root.appending(path: "predictions.json")
        guard !FileManager.default.fileExists(atPath: destination.path) else { throw CocoaError(.fileWriteFileExists) }
        let decoder = JSONDecoder()
        let input = try decoder.decode(Input.self, from: Data(contentsOf: root.appending(path: "inputs.json")))
        let cachedData = try Data(contentsOf: root.appending(path: "cached-v3.json"))
        let cache = try decoder.decode(Cache.self, from: cachedData)
        guard cache.finishedAt != nil, cache.engineVersion == "culling-auto-v3",
              cache.benchmarkSHA256 == input.benchmarkSHA256,
              Set(cache.rows.map(\.id)) == Set(input.items.map(\.id)),
              cache.rows.count == input.items.count,
              cache.rows.allSatisfy({ $0.failure == nil && $0.overview != nil && $0.final != nil }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let config = try ModelConfigurationStore.load()
        XCTAssertEqual(config.description.modelID, cache.modelID)
        guard config.description.modelID == cache.modelID else { throw CocoaError(.fileReadCorruptFile) }
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let analyzer = CullingAutoAnalyzer(endpoint: config.description, apiKey: credentials.description)
        let inspector = CullingMediaInspector.shared
        let cached = Dictionary(uniqueKeysWithValues: cache.rows.map { ($0.id, $0) })
        var output = Output(benchmarkSHA256: input.benchmarkSHA256, codeSHA256: input.codeSHA256,
            modelID: cache.modelID, engineVersion: CullingAutoAnalyzer.engineVersion,
            cachedPredictionsSHA256: hash(cachedData), cachedCodeSHA256: cache.codeSHA256,
            replayHarnessSHA256: hash(try Data(contentsOf: URL(fileURLWithPath: #filePath))),
            rows: input.items.map { Row(id: $0.id) })
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        func save() throws { try encoder.encode(output).write(to: destination, options: .atomic) }
        var sources: [CullingAnalysisInput] = []
        for item in input.items {
            let url = URL(fileURLWithPath: item.path)
            guard hash(try Data(contentsOf: url)) == item.sha256 else { throw CocoaError(.fileReadCorruptFile) }
            let file = try FileFingerprint.snapshot(for: url)
            let media = try await MediaProbe.inspect(url: url)
            guard media.mediaKind == .image else { throw CocoaError(.fileReadCorruptFile) }
            let asset = MediaAssetRecord(id: item.id, rootID: "isolated-replay", relativePath: url.lastPathComponent,
                standardizedPath: url.path, fileSize: file.fileSize, modificationDate: file.modificationDate,
                durationMS: 0, videoTrackCount: 0, audioTrackCount: 0, isPlayable: media.isPlayable,
                fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: file), status: .ready,
                errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: .image,
                pixelWidth: media.pixelWidth, pixelHeight: media.pixelHeight)
            sources.append(CullingAnalysisInput(asset: asset, url: url))
        }
        for start in stride(from: 0, to: sources.count, by: CullingAutoAnalyzer.photoBatchSize) {
            let began = Date()
            let batch = Array(sources[start..<min(start + CullingAutoAnalyzer.photoBatchSize, sources.count)])
            var evidence: [CullingAutoAnalyzer.BatchEvidence] = []
            var rows: [[String: Any]] = []
            for (i, source) in batch.enumerated() {
                let old = try XCTUnwrap(cached[source.asset.id]?.overview?.analysis)
                let dimensions = try XCTUnwrap(old.dimensionScores)
                let photo = try await inspector.autoPhotoEvidence(asset: source.asset, url: source.url, mode: .overview)
                evidence.append(.init(input: source, jpeg: Data(), hash: photo.perceptualHash,
                    variance: photo.luminanceVariance, coverage: old.coverage,
                    aestheticScore: try CullingMediaInspector.aestheticScore(for: photo.overview)))
                rows.append(["i": i, "r": dimensions.map { Int($0 * 2) },
                    "p": old.strengths.first ?? "", "n": old.issues.first { $0.code == "editorial_limitation" }?.title ?? "",
                    "q": old.issues.contains { $0.code == "detail_review_pending" && $0.severity == "warning" }])
            }
            let text = String(decoding: try JSONSerialization.data(withJSONObject: ["items": rows]), as: UTF8.self)
            let results = try CullingAutoAnalyzer.parsePhotoBatch(text, evidence: evidence, modelID: cache.modelID)
            for (i, result) in results.enumerated() {
                output.rows[start + i].overview = result.suggestion
                output.rows[start + i].final = result.suggestion
                output.rows[start + i].failure = result.failure
            }
            output.cachedOverviewCount += batch.count
            output.overviewSeconds += Date().timeIntervalSince(began)
            try save()
        }
        for i in sources.indices {
            guard output.rows[i].overview?.analysis?.issues.contains(where: { $0.code == "detail_review_pending" }) == true else { continue }
            let began = Date(), source = sources[i]
            do {
                let old = try XCTUnwrap(cached[source.asset.id])
                if old.detailSeconds != nil {
                    let photo = try await inspector.autoPhotoEvidence(asset: source.asset, url: source.url)
                    var suggestion = try XCTUnwrap(old.final)
                    var report = try XCTUnwrap(suggestion.analysis)
                    let native = photo.details.contains { $0.sourcePixelDetail }
                    guard report.assessmentMode == (native ? "native" : "overview") else { throw CocoaError(.fileReadCorruptFile) }
                    report.photoCalibration = photo.aestheticScore.map { .init(visionScore: $0) }
                    report.score = Double(try CullingScoring.legacyScore(for: XCTUnwrap(report.dimensionScores), photoCalibration: report.photoCalibration))
                    report.engineVersion = CullingAutoAnalyzer.engineVersion
                    suggestion.grade = suggestion.grade == -1 ? -1 : try CullingScoring.legacyGrade(for: report.score)
                    if suggestion.grade == 5 { XCTAssertGreaterThanOrEqual(report.strengths.count, 2) }
                    suggestion.analysis = report; suggestion.sourceFingerprint = source.asset.fingerprint
                    suggestion.createdAt = Date(); suggestion.revision = UUID().uuidString
                    output.rows[i].final = suggestion
                    output.cachedDetailCount += 1
                } else {
                    output.rows[i].final = try await analyzer.analyze(asset: source.asset, url: source.url, purpose: input.purpose)
                    output.freshDetailCount += 1
                }
                _ = try await inspector.verifySource(asset: source.asset, url: source.url)
            } catch { output.rows[i].failure = error.localizedDescription }
            output.rows[i].detailSeconds = Date().timeIntervalSince(began)
            try save()
        }
        for item in input.items {
            XCTAssertEqual(hash(try Data(contentsOf: URL(fileURLWithPath: item.path))), item.sha256)
        }
        output.finishedAt = Date(); try save()
        XCTAssertTrue(output.rows.allSatisfy { $0.failure == nil && $0.final != nil })
        print("Development replay: \(output.cachedOverviewCount) cached overviews, \(output.cachedDetailCount) cached details, \(output.freshDetailCount) new real-model details")
    }

    private func hash(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
