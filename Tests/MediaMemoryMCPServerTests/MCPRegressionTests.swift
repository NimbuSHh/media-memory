import Foundation
import MediaMemoryCore
@testable import MediaMemoryMCPServer
import XCTest

final class MCPRegressionTests: XCTestCase {
    func testDuplicateRelativePathsRequireStableAssetID() async throws {
        let fixture = try await MCPSearchFixture()
        let other = try await fixture.addSamePathInAnotherRoot()
        let backend = try await fixture.makeBackend()
        let ambiguous = try await backend.call(name: "get_video_detail", arguments: .object([
            "path": .string("clip.mp4")
        ]))
        XCTAssertTrue(ambiguous.isError)
        XCTAssertTrue(ambiguous.text.contains("assetID"))

        for id in [fixture.assetID, other.id] {
            let detail = try await backend.call(name: "get_video_detail", arguments: .object([
                "assetID": .string(id), "path": .string("clip.mp4")
            ]))
            XCTAssertFalse(detail.isError)
            XCTAssertEqual(detail.structuredContent?["assetID"], .string(id))
        }
        let missing = try await backend.call(name: "get_video_detail", arguments: .object([
            "assetID": .string("unknown-id"), "path": .string("clip.mp4")
        ]))
        XCTAssertTrue(missing.isError, "无效 ID 不得悄悄退回另一个同名媒体")
    }

    func testTranscriptsAreOmittedUnlessExplicitlyRequested() async throws {
        let fixture = try await MCPSearchFixture()
        let backend = try await fixture.makeBackend()
        for include in [nil, JSONValue.bool(false), JSONValue.bool(true)] {
            var arguments: [String: JSONValue] = ["path": .string("clip.mp4")]
            if let include { arguments["includeTranscripts"] = include }
            let detail = try await backend.call(name: "get_video_detail", arguments: .object(arguments))
            let segments = try XCTUnwrap(detail.structuredContent?["segments"])
            guard case .array(let values) = segments else { return XCTFail("缺少分段") }
            for segment in values {
                XCTAssertEqual(segment["transcripts"] != nil, include == .bool(true))
            }
            XCTAssertEqual(detail.text.contains("台词:"), include == .bool(true))
        }
    }

    func testEvidenceRecommitExposesStaleDescriptionUntilRegenerated() async throws {
        let fixture = try await MCPSearchFixture()
        let backend = try await fixture.makeBackend()
        func saveDescription(reported: Bool = false) async throws {
            let metadata = reported ? #","generationModel":{"requestedID":"router","reportedID":"vision-v2"}"# : ""
            let json = #"{"summary":"站台上的人群","visibleDetails":[],"uncertainty":[]\#(metadata)}"#
            let description = try JSONDecoder().decode(SegmentDescription.self, from: Data(json.utf8))
            let revision = try await fixture.writer.descriptionInputRevision(segmentID: fixture.segmentID)
            try await fixture.writer.saveDescription(
                segmentID: fixture.segmentID,
                sourceFingerprint: "stable-fingerprint",
                expectedInputRevision: try XCTUnwrap(revision),
                modelID: reported ? "router@0011223344556677" : "description-model",
                runtimeVersion: "test",
                promptVersion: "prompt-v1",
                inputVersion: "description-v1",
                description: description
            )
        }
        func detail() async throws -> MCPToolOutcome {
            try await backend.call(name: "get_video_detail", arguments: .object([
                "assetID": .string(fixture.assetID)
            ]))
        }
        func firstDescription(_ outcome: MCPToolOutcome) throws -> JSONValue {
            guard case .array(let segments) = outcome.structuredContent?["segments"] else {
                throw MCPSearchFixture.FixtureError.missingJob
            }
            return try XCTUnwrap(segments.first?["description"])
        }
        try await saveDescription()
        let initial = try await detail()
        XCTAssertEqual(try firstDescription(initial)["isEvidenceCurrent"], .bool(true))
        try await fixture.recommitEvidence()
        let stale = try await detail()
        XCTAssertEqual(try firstDescription(stale)["isEvidenceCurrent"], .bool(false))
        XCTAssertTrue(stale.text.contains("证据已更新"))
        XCTAssertEqual(try firstDescription(stale)["modelID"], .string("description-model"))
        XCTAssertEqual(try firstDescription(stale)["requestedModelID"], .string("description-model"))
        XCTAssertEqual(try firstDescription(stale)["reportedModelID"], .null)
        try await saveDescription(reported: true)
        let fresh = try await detail()
        XCTAssertEqual(try firstDescription(fresh)["isEvidenceCurrent"], .bool(true))
        XCTAssertFalse(fresh.text.contains("证据已更新"))
        XCTAssertEqual(try firstDescription(fresh)["modelID"], .string("router@0011223344556677"))
        XCTAssertEqual(try firstDescription(fresh)["requestedModelID"], .string("router"))
        XCTAssertEqual(try firstDescription(fresh)["reportedModelID"], .string("vision-v2"))
    }

    func testServerVersionComesFromHostAppInfoPlist() throws {
        let root = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appending(component: "Example.app/Contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["CFBundleShortVersionString": "9.8.7"], format: .binary, options: 0
        )
        try info.write(to: contents.appending(component: "Info.plist"))
        XCTAssertEqual(MediaMemoryMCPServerDefaults.applicationVersion(
            executableURL: contents.appending(component: "MacOS/media-memory-mcp")
        ), "9.8.7")
        XCTAssertEqual(MediaMemoryMCPServerDefaults.applicationVersion(executableURL: nil), "development")
    }
}
