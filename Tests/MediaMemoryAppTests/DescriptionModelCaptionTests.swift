import Foundation
@testable import MediaMemoryApp
import MediaMemoryCore
import XCTest

@MainActor
final class DescriptionModelCaptionTests: XCTestCase {
    private let endpoint = ModelEndpoint(transport: .openAIChatCompletion, endpointURL: nil, modelID: "new-router")

    func testPendingDescriptionUsesTheActiveConfiguration() {
        XCTAssertEqual(ContentView.descriptionModelCaption(cached: nil, endpoint: endpoint), "当前描述模型：new-router")
        XCTAssertEqual(ContentView.descriptionModelCaption(cached: nil, endpoint: nil), "尚未取得描述模型配置")
    }

    func testCachedDescriptionKeepsItsOwnSourceAfterSwitch() throws {
        let json = """
        {"summary":"test","visibleDetails":[],"uncertainty":[],
         "generationModel":{"requestedID":"old-router","reportedID":"served-model@v2"}}
        """
        let cached = try record(id: "old-router@0011223344556677", json: json)
        XCTAssertEqual(ContentView.descriptionModelCaption(cached: cached, endpoint: endpoint), "生成模型：served-model@v2")
    }

    func testHistoricalAndMissingSources() throws {
        for storedID in ["old-router@v1", "old-router@v1@0011223344556677"] {
            XCTAssertEqual(ContentView.descriptionModelCaption(cached: try record(id: storedID), endpoint: endpoint),
                           "生成时请求的模型：old-router@v1")
        }
        XCTAssertEqual(ContentView.descriptionModelCaption(cached: try record(id: ""), endpoint: endpoint), "生成模型未记录")
    }

    private func record(id: String, json: String = #"{"summary":"test","visibleDetails":[],"uncertainty":[]}"#) throws -> CachedSegmentDescription {
        let description = try JSONDecoder().decode(SegmentDescription.self, from: Data(json.utf8))
        return CachedSegmentDescription(description: description, inputVersion: "input", promptVersion: "prompt",
                                        modelID: id, createdAt: Date())
    }
}
