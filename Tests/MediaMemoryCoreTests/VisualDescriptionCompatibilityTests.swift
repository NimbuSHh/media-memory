import Foundation
import Synchronization
@testable import MediaMemoryCore
import XCTest

final class VisualDescriptionCompatibilityTests: XCTestCase {
    private let item = #"{"summary":"蓝底白圆","visible_details":["圆"],"uncertainty":["来源未知"]}"#

    func testModelIndependentWrappersAndReasoning() throws {
        let wrapped = #"<think>示例 {"summary":"思考内容"}</think> 结果 [{"output":{"frame":{"summary":"蓝底白圆","visibleDetails":"圆","uncertainty":"来源未知"}}}]"#
        XCTAssertEqual(try VisualDescriptionOutput.decode(wrapped), try VisualDescriptionOutput.decode(item))
    }

    func testAmbiguousPartialOrEmptyDescriptionsAreNeverAccepted() {
        for text in [
            "[\(item),\(item)]", "[\(item)", "\(item) {", "\(item)\n\(item)", "<think>\(item)",
            #"{ "summary":"  ", "visible_details":[], "uncertainty":[] }"#,
            #"{ "summary":"蓝底白圆", "visible_details":[3], "uncertainty":[] }"#,
            #"{ "result":{}, "alternative":{} }"#
        ] {
            XCTAssertThrowsError(try VisualDescriptionOutput.decode(text), text)
        }
    }

    func testSplitContentOnlyUsesVisibleText() throws {
        let parts: [[String: String]] = [
            ["type": "reasoning", "text": "unusable"],
            ["type": "text", "text": String(item.prefix(12))],
            ["type": "text", "text": String(item.dropFirst(12))]
        ]
        let reply = try completion(content: parts)
        let description = try VisualDescriptionOutput.readCompletion(Data(reply.utf8), requestedModelID: "alias")
        XCTAssertEqual(description.summary, "蓝底白圆")
        XCTAssertEqual(description.generationModel?.displayName, "alias")
        XCTAssertNil(description.generationModel?.reportedID)
    }

    func testTruncationRegeneratesWithSchemaAndTheOriginalFramesAndEvidence() async throws {
        // Even parseable text is incomplete when the service reports a length stop.
        let scenario = try DescriptionScenario([
            (200, completion(content: item, finish: "length")), (200, completion(content: item))
        ])
        let result = try await scenario.describe()
        XCTAssertEqual(result.uncertainty, ["来源未知"])
        let requests = try scenario.requests()
        XCTAssertEqual(requests.count, 2)
        let first = try XCTUnwrap(requests.first)
        let retry = try XCTUnwrap(requests.last)
        XCTAssertNil(first["response_format"])
        let format = try XCTUnwrap(retry["response_format"] as? [String: Any])
        XCTAssertEqual(format["type"] as? String, "json_schema")
        XCTAssertEqual(retry["max_tokens"] as? Int, 1600)
        let firstMessages = try XCTUnwrap(first["messages"] as? [[String: Any]])
        let retryMessages = try XCTUnwrap(retry["messages"] as? [[String: Any]])
        let firstUser = try XCTUnwrap(firstMessages.last as NSDictionary?)
        XCTAssertTrue(firstUser.isEqual(retryMessages.last as NSDictionary?))
        let content = try XCTUnwrap(retryMessages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.filter { $0["type"] as? String == "image_url" }.count, 2)
        XCTAssertTrue((content.first?["text"] as? String)?.contains("测试证据") == true)
    }

    func testUnsupportedSchemaFallsBackAndIsRememberedByModel() async throws {
        let bad = try completion(content: "没有提供结构化数据")
        let good = try completion(content: item)
        let unsupported = (422, "response_format json_schema is not supported")
        let scenario = DescriptionScenario([(200, bad), unsupported, (200, good), (200, bad), (200, good),
                                            (200, bad), (200, good)])
        for model in ["first", "first", "second"] {
            let result = try await scenario.describe(model: model)
            XCTAssertEqual(result.summary, "蓝底白圆")
        }
        let requests = try scenario.requests()
        XCTAssertEqual(requests.map { $0["response_format"] != nil },
                       [false, true, false, false, false, false, true])
    }

    func testUnsupportedGenerationOptionsAreNegotiatedBeforeRetryingContent() async throws {
        let scenario = try DescriptionScenario([
            (422, "chat_template_kwargs: Extra inputs are not permitted"),
            (400, "unknown parameter max_tokens; use max_completion_tokens"),
            (400, "temperature only the default value is supported"),
            (200, completion(content: item)), (200, completion(content: item))
        ])
        _ = try await scenario.describe()
        _ = try await scenario.describe()
        let requests = try scenario.requests()
        XCTAssertEqual(requests.count, 5)
        for payload in requests.suffix(2) {
            XCTAssertNil(payload["chat_template_kwargs"])
            XCTAssertNil(payload["temperature"])
            XCTAssertNil(payload["max_tokens"])
            XCTAssertEqual(payload["max_completion_tokens"] as? Int, 800)
            XCTAssertNil(payload["response_format"])
        }
    }

    func testPermanentErrorsAndRefusalsDoNotTriggerMoreGenerations() async throws {
        let refusal = try completion(content: [["type": "refusal", "refusal": "拒绝"]])
        for (status, body) in [(401, "invalid credentials"), (429, "rate limit"), (503, "unavailable"),
                               (400, "model does not support image input"), (200, refusal)] {
            let scenario = DescriptionScenario([(status, body)])
            do {
                _ = try await scenario.describe()
                XCTFail("意外接受失败响应")
            } catch {
                XCTAssertEqual(try scenario.requests().count, 1)
            }
        }
    }

    func testMalformedSecondAnswerStopsAfterOneRegeneration() async throws {
        let invalid = try completion(content: "这不是结构化描述")
        let scenario = DescriptionScenario([(200, invalid), (200, invalid)])
        do {
            _ = try await scenario.describe()
            XCTFail("不能将无法确认的回复写入描述")
        } catch let ModelServiceError.invalidModelOutput(reason) {
            XCTAssertTrue(reason.contains("重新生成后"))
        }
        XCTAssertEqual(try scenario.requests().count, 2)
    }

    private func completion(content: Any, finish: String = "stop") throws -> String {
        let data = try JSONSerialization.data(withJSONObject: [
            "choices": [["finish_reason": finish, "message": ["content": content]]]
        ])
        return String(decoding: data, as: UTF8.self)
    }
}

final class DescriptionScenario: Sendable {
    private struct Exchange: Sendable {
        let replies: [(Int, String)]
        var requests: [Data] = []
    }
    private static let exchanges = Mutex<[String: Exchange]>([:])
    private let path = "/scenario/" + UUID().uuidString
    private let client: HTTPModelClient

    init(_ replies: [(Int, String)]) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ModelURLProtocol.self]
        client = HTTPModelClient(session: URLSession(configuration: configuration))
        Self.exchanges.withLock { $0[path] = Exchange(replies: replies) }
    }

    deinit { Self.exchanges.withLock { $0[path] = nil } }

    static func respond(path: String, payload: [String: Any]) -> (Int, String) {
        let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data()
        return exchanges.withLock { table in
            guard var exchange = table[path] else { return (500, "unknown scenario") }
            let index = exchange.requests.count
            exchange.requests.append(data)
            table[path] = exchange
            return index < exchange.replies.count ? exchange.replies[index] : (500, "unexpected retry")
        }
    }

    func requests() throws -> [[String: Any]] {
        let requests = Self.exchanges.withLock { $0[path]?.requests ?? [] }
        return try requests.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? [String: Any]) }
    }

    func describe(model: String = "vision") async throws -> SegmentDescription {
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".png")
        try Data([1, 2]).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        return try await client.describeSegment(
            endpointURL: URL(string: "https://models.example" + path)!, apiKey: "",
            kind: .video, images: [.init(timeMS: 0, url: file), .init(timeMS: 1000, url: file)],
            evidenceText: "测试证据", modelID: model
        )
    }
}
