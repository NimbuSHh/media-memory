import Foundation
@testable import MediaMemoryCore
import XCTest

/// Opt-in paired diagnostic on explicitly supplied local photos. No live store
/// writes; all output remains beside the supplied fixture. Never prints secrets.
final class CullingComparisonPromptProbeTests: XCTestCase, @unchecked Sendable {
    struct Fixture: Decodable {
        var label: String
        var request: CullingComparisonRequest
        var assets: [CullingAssetSnapshot]
    }
    struct Observation: Codable {
        var label: String
        var repetition: Int
        var variant: String
        var seconds: Double
        var inputTokens: Int?
        var outputTokens: Int?
        var response: CullingComparisonResponse?
        var failure: String?
    }
    func testPairedCompactPromptOnExplicitLocalEvidence() async throws {
        guard let path = ProcessInfo.processInfo.environment["MEDIA_MEMORY_COMPARISON_PROMPT_PROBE"] else {
            throw XCTSkip("Explicit local prompt probe required")
        }
        let root = URL(fileURLWithPath: path, isDirectory: true)
        let fixtures = try JSONDecoder().decode([Fixture].self,
            from: Data(contentsOf: root.appendingPathComponent("prompt-probe-fixtures.json")))
        let config = try ModelConfigurationStore.load()
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let endpoint = try CullingAutoAnalyzer.resolveEndpoint(config.description, apiKey: credentials.description)
        XCTAssertTrue(["127.0.0.1", "localhost", "::1"].contains(endpoint.url.host ?? ""))
        guard ["127.0.0.1", "localhost", "::1"].contains(endpoint.url.host ?? "") else { return }
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.requestCachePolicy = .reloadIgnoringLocalCacheData
        sessionConfig.connectionProxyDictionary = [:]
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        var observations: [Observation] = []
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        for (index, fixture) in fixtures.enumerated() {
            var pictures: [CullingComparisonService.Picture] = []
            for asset in fixture.assets {
                let url = URL(fileURLWithPath: asset.standardizedPath)
                let evidence = try await CullingMediaInspector.shared.autoPhotoEvidence(asset: asset.mediaAsset, url: url, mode: .overview)
                let jpeg = try CullingComparisonService.encode(evidence.overview, maximumDimension: 768)
                let stamp = try XCTUnwrap(fixture.request.images.first { $0.assetID == asset.id })
                XCTAssertEqual(CullingComparisonDigest.dataDigest(jpeg), stamp.pixelDigest)
                pictures.append(.init(jpeg: jpeg, stamp: stamp, metrics: evidence.metrics))
            }
            for repetition in 0..<2 {
                let variants = (index + repetition).isMultiple(of: 2) ? ["legacy", "compact"] : ["compact", "legacy"]
                for variant in variants {
                    if FileManager.default.fileExists(atPath: root.appendingPathComponent("stop-prompt-probe").path) { return }
                    var request = try CullingComparisonService.makeRequest(fixture.request, pictures: pictures,
                        purpose: "本次拍摄的展示与留存", endpoint: endpoint, apiKey: credentials.description)
                    if variant == "compact" {
                        var body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
                        var messages = try XCTUnwrap(body["messages"] as? [[String: Any]])
                        messages[0]["content"] = CullingComparisonService.systemPrompt
                        body["messages"] = messages
                        request.httpBody = try JSONSerialization.data(withJSONObject: body)
                    }
                    let start = Date()
                    let (data, transport) = try await session.data(for: request)
                    let elapsed = Date().timeIntervalSince(start)
                    XCTAssertEqual((transport as? HTTPURLResponse)?.statusCode, 200)
                    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let usage = body["usage"] as? [String: Any]
                    let choices = try XCTUnwrap(body["choices"] as? [[String: Any]])
                    let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
                    let text = try XCTUnwrap(message["content"] as? String)
                    var observation = Observation(label: fixture.label, repetition: repetition, variant: variant,
                        seconds: elapsed, inputTokens: usage?["prompt_tokens"] as? Int,
                        outputTokens: usage?["completion_tokens"] as? Int)
                    do { observation.response = try CullingComparisonProtocol.parse(Data(text.utf8), request: fixture.request) }
                    catch { observation.failure = error.localizedDescription }
                    observations.append(observation)
                    try encoder.encode(observations).write(to: root.appendingPathComponent("prompt-probe-results.json"), options: .atomic)
                    print("Prompt probe \(fixture.label) \(repetition + 1) \(variant): \(String(format: "%.2f", elapsed))s; valid=\(observation.response != nil)")
                }
            }
        }
    }
}
