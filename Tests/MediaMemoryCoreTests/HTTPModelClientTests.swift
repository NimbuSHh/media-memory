import Foundation
@testable import MediaMemoryCore
import XCTest

final class HTTPModelClientTests: XCTestCase {
    func testQwen4DescriptionFromCapabilityTest() throws {
        let content = """
        {
          "shapes": [{
            "summary": "图片展示了一个纯蓝色背景，中心位置有一个白色的圆形。",
            "visible_details": ["背景颜色为纯蓝色。", "图像中心有一个白色的圆形。", "圆形边缘清晰，无阴影或渐变。"],
            "uncertainty": ["无法确认该图形的具体用途或来源。"]
          }]
        }
        """
        XCTAssertEqual(try VisualDescriptionOutput.decode(content), SegmentDescription(
            summary: "图片展示了一个纯蓝色背景，中心位置有一个白色的圆形。",
            visibleDetails: ["背景颜色为纯蓝色。", "图像中心有一个白色的圆形。", "圆形边缘清晰，无阴影或渐变。"],
            uncertainty: ["无法确认该图形的具体用途或来源。"]
        ))
    }

    func testQwen4WrapperRequiresOneCompleteDescription() {
        let item = #"{"summary":"蓝底白圆","visible_details":[],"uncertainty":[]}"#
        for body in ["[]", "[\(item),\(item)]", #"[{"summary":"蓝底白圆"}]"#] {
            XCTAssertThrowsError(try VisualDescriptionOutput.decode(#"{"shapes":\#(body)}"#))
        }
    }

    func testCapabilityContractsDecodeProviderNeutralResponses() async throws {
        let temporary = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-http-model-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let audio = temporary.appending(path: "test.wav")
        let image = temporary.appending(path: "test.png")
        try Data([0, 1, 2, 3]).write(to: audio)
        try Data([4, 5, 6, 7]).write(to: image)

        let client = HTTPModelClient(session: makeSession())
        let transcription = try await client.transcribe(
            endpointURL: URL(string: "https://models.example/audio")!,
            apiKey: "",
            audioURL: audio,
            modelID: "asr"
        )
        XCTAssertEqual(transcription.text, "ok")

        let alignment = try await client.align(
            endpointURL: URL(string: "https://models.example/align")!,
            apiKey: "test-key",
            audioURL: audio,
            text: "ok",
            language: "English",
            modelID: "aligner"
        )
        XCTAssertEqual(alignment.first?.startMS, 10)

        let embedding = try await client.embed(
            endpointURL: URL(string: "https://models.example/embed")!,
            apiKey: "test-key",
            text: "query",
            imageURLs: [image],
            instruction: "retrieve",
            modelID: "embedding"
        )
        XCTAssertEqual(embedding.dimension, 3)

        let description = try await client.describeSegment(
            endpointURL: URL(string: "https://models.example/chat")!,
            apiKey: "test-key",
            kind: .image,
            images: [TimedImageInput(timeMS: 0, url: image)],
            evidenceText: "fixture",
            modelID: "vision"
        )
        XCTAssertEqual(description.summary, "blue test image")
        XCTAssertEqual(description.generationModel?.requestedID, "vision")
        XCTAssertEqual(description.generationModel?.reportedID, "vision-backend-v2")
    }

    /// oMLX 的 MTP 与 grammar 约束互斥：描述请求禁止携带 response_format，
    /// 且必须显式关闭思考，否则思考 token 抵消投机解码收益。
    func testDescriptionPayloadReliesOnPromptContractForJSON() async throws {
        let image = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-payload-\(UUID().uuidString).png")
        try Data([4, 5, 6, 7]).write(to: image)
        defer { try? FileManager.default.removeItem(at: image) }

        let client = HTTPModelClient(session: makeSession())
        _ = try await client.describeSegment(
            endpointURL: URL(string: "https://models.example/chat")!,
            apiKey: "test-key",
            kind: .video,
            images: [TimedImageInput(timeMS: 0, url: image)],
            evidenceText: "fixture",
            modelID: "vision"
        )

        let payload = try XCTUnwrap(ModelURLProtocol.lastChatPayload)
        XCTAssertNil(payload["response_format"])
        let templateArguments = try XCTUnwrap(payload["chat_template_kwargs"] as? [String: Any])
        XCTAssertEqual(templateArguments["enable_thinking"] as? Bool, false)
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(payload["temperature"] as? Int, 0)
    }

    func testRequestProofTracksBytesTimeAndEvidenceButNotScratchPath() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "a.jpg")
        let second = root.appending(path: "b.jpg")
        try Data([1, 2, 3]).write(to: first)
        try FileManager.default.copyItem(at: first, to: second)
        let client = HTTPModelClient(session: makeSession())
        func run(_ file: URL, _ time: Int64, _ text: String, _ candidate: VerifiedDescription.Candidate?) async throws -> VerifiedDescription {
            try await client.verifiedDescription(
                endpointURL: URL(string: "https://models.example/chat")!, apiKey: "test-key",
                kind: .video, images: [.init(timeMS: time, url: file)], evidenceText: text,
                modelID: "vision", candidate: candidate, verify: true
            )
        }
        let output = try await run(first, 1_000, "原文", nil)
        let candidate = VerifiedDescription.Candidate(
            runID: "original", digest: try XCTUnwrap(output.requestDigest), value: output.value
        )
        let moved = try await run(second, 1_000, "原文", candidate)
        XCTAssertEqual(moved.reusedRunID, "original")
        let later = try await run(second, 2_000, "原文", candidate)
        let edited = try await run(second, 1_000, "改动", candidate)
        XCTAssertNil(later.reusedRunID)
        XCTAssertNil(edited.reusedRunID)
        try Data([1, 2, 4]).write(to: second)
        let replacement = try await run(second, 1_000, "原文", candidate)
        XCTAssertNil(replacement.reusedRunID)
    }

    func testHTTPErrorPreservesStatusAndUsefulBody() async throws {
        let client = HTTPModelClient(session: makeSession())
        let audio = FileManager.default.temporaryDirectory
            .appending(path: "media-memory-http-error-\(UUID().uuidString).wav")
        try Data([0]).write(to: audio)
        defer { try? FileManager.default.removeItem(at: audio) }

        do {
            _ = try await client.transcribe(
                endpointURL: URL(string: "https://models.example/unauthorized")!,
                apiKey: "wrong",
                audioURL: audio,
                modelID: "asr"
            )
            XCTFail("Expected HTTP failure")
        } catch let error as ModelServiceError {
            guard case let .httpStatus(status, message) = error else {
                return XCTFail("Unexpected error: \(error)")
            }
            XCTAssertEqual(status, 401)
            XCTAssertTrue(message.contains("invalid key"))
        }
    }

    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

final class ModelURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var lastChatPayload: [String: Any]?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        let status: Int
        let body: String
        switch path {
        case let path where path.hasPrefix("/scenario/"):
            let payload = Self.decodeBody(request) ?? [:]
            (status, body) = DescriptionScenario.respond(path: path, payload: payload)
        case "/audio":
            status = request.value(forHTTPHeaderField: "Authorization") == nil ? 200 : 400
            body = #"{"text":"ok","language":"en","duration":0.5}"#
        case "/align":
            status = request.value(forHTTPHeaderField: "Authorization") == "Bearer test-key" ? 200 : 401
            body = #"{"items":[{"text":"ok","start_ms":10,"end_ms":120}]}"#
        case "/embed":
            status = 200
            body = #"{"dimension":3,"vector":[1,0,0],"norm":1}"#
        case "/chat":
            status = 200
            Self.lastChatPayload = Self.decodeBody(request) ?? [:]
            body = #"{"model":"vision-backend-v2","choices":[{"message":{"content":"```json\n{\"summary\":\"blue test image\",\"visible_details\":[\"blue\"],\"uncertainty\":[]}\n```"}}]}"#
        default:
            status = 401
            body = #"{"error":"invalid key"}"#
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func decodeBody(_ request: URLRequest) -> [String: Any]? {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var collected = Data()
            let bufferSize = 4_096
            var buffer = [UInt8](repeating: 0, count: bufferSize)
            while stream.hasBytesAvailable {
                let read = stream.read(&buffer, maxLength: bufferSize)
                guard read > 0 else { break }
                collected.append(buffer, count: read)
            }
            data = collected
        }
        guard let data, let payload = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }
        return payload as? [String: Any]
    }
}
