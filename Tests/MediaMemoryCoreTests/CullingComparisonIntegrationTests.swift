import Foundation
@testable import MediaMemoryCore
import XCTest

/// An explicit local diagnostic only. It reads supplied snapshots and saves the
/// response in that same directory, without opening or mutating the live store.
final class CullingComparisonIntegrationTests: XCTestCase, @unchecked Sendable {
    func testRecordedLocalResponseWithoutModelCall() throws {
        guard let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_JOINT_REPLAY"] else {
            throw XCTSkip("Explicit recorded local response required")
        }
        let root = URL(fileURLWithPath: directory)
        let request = try JSONDecoder().decode(CullingComparisonRequest.self,
            from: Data(contentsOf: root.appending(path: "request-stamps.json")))
        let transport = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: root.appending(path: "response.json"))) as? [String: Any])
        let choices = try XCTUnwrap(transport["choices"] as? [[String: Any]])
        let message = try XCTUnwrap(choices.first?["message"] as? [String: Any])
        let text = try XCTUnwrap(message["content"] as? String)
        let response = try CullingComparisonProtocol.parse(Data(text.utf8), request: request)
        XCTAssertEqual(Set(response.inputIDs), Set(request.memberIDs))
    }

    func testLocalJointResponseOnExplicitInputs() async throws {
        guard let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_JOINT_PROBE"] else {
            throw XCTSkip("Explicit local diagnostic inputs are required")
        }
        let root = URL(fileURLWithPath: directory)
        var run = try JSONDecoder().decode(CullingComparisonRun.self, from: Data(contentsOf: root.appending(path: "run.json")))
        run.resume(); run.contextRevision = nil
        if ProcessInfo.processInfo.environment["MEDIA_MEMORY_JOINT_PROBE_INCLUDE_SCORES"] == "1" { run.attemptedScoringIDs = [] }
        let snapshots = try JSONDecoder().decode([CullingAssetSnapshot].self, from: Data(contentsOf: root.appending(path: "inputs.json")))
        let configuration = try ModelConfigurationStore.load()
        let credentials = try ModelCredentialStore.loadStoredModelCredentials(for: [.description])
        let sessionConfig = URLSessionConfiguration.ephemeral
        sessionConfig.protocolClasses = [LocalJointDiagnosticProtocol.self]
        let session = URLSession(configuration: sessionConfig)
        defer { session.invalidateAndCancel() }
        let service = CullingComparisonService(endpoint: configuration.description, apiKey: credentials.description, session: session)
        let result = try await service.advance(run: run, inputs: snapshots.map {
            .init(asset: $0.mediaAsset, url: URL(fileURLWithPath: $0.standardizedPath))
        }, purpose: "本次拍摄的展示与留存", scoringIDs: Set(snapshots.map(\.id))) { dispatched in
            try JSONEncoder().encode(dispatched.pendingRequest).write(to: root.appending(path: "request-stamps.json"))
        }
        try JSONEncoder().encode(result).write(to: root.appending(path: "result.json"))
        print("Joint diagnostic status: \(result.status.rawValue); reason: \(result.reason ?? "none")")
    }
}

private final class LocalJointDiagnosticProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let request = request
        Task { @Sendable [self, request] in
            do {
                let configuration = URLSessionConfiguration.ephemeral
                configuration.protocolClasses = []
                let session = URLSession(configuration: configuration)
                defer { session.invalidateAndCancel() }
                let (data, response) = try await session.data(for: request)
                if let directory = ProcessInfo.processInfo.environment["MEDIA_MEMORY_JOINT_PROBE"] {
                    try data.write(to: URL(fileURLWithPath: directory).appending(path: "response.json"), options: .atomic)
                }
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
    override func stopLoading() { }
}
