import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingPhotoBatchAnalyzerTests: XCTestCase, @unchecked Sendable {
    func testCalibrationChangesScoresWithoutCreatingOrHidingDetailDoubts() throws {
        var photos = evidence(ids: ["promoted", "demoted", "missing", "promoted-doubt", "demoted-doubt"])
        photos[0].aestheticScore = 1
        photos[1].aestheticScore = -1
        photos[3].aestheticScore = 1
        photos[4].aestheticScore = -1
        let results = try parse([row(0, ratings: [6, 6, 6, 6, 6]),
                                 row(1, ratings: [8, 8, 8, 8, 8]),
                                 row(2, ratings: [6, 6, 6, 6, 6]),
                                 row(3, ratings: [2, 6, 6, 6, 6], negative: "主体疑似失焦"),
                                 row(4, ratings: [2, 6, 6, 6, 6], negative: "主体疑似失焦")], evidence: photos)
        XCTAssertEqual(results.prefix(3).map { $0.suggestion?.analysis?.score }, [3.5, 3, 3])
        XCTAssertEqual(results.prefix(3).map { $0.suggestion?.grade }, [4, 3, 3])
        for result in results.prefix(3) { XCTAssertNil(pendingIssue(result)) }
        for result in results.suffix(2) {
            XCTAssertEqual(pendingIssue(result)?.title, "核对主体对焦")
            XCTAssertEqual(pendingIssue(result)?.severity, "warning")
        }
        XCTAssertNotEqual(results[3].suggestion?.grade, results[4].suggestion?.grade)
        XCTAssertNotNil(results[0].suggestion?.analysis?.photoCalibration)
        XCTAssertNotNil(results[1].suggestion?.analysis?.photoCalibration)
        XCTAssertNil(results[2].suggestion?.analysis?.photoCalibration)
    }

    func testOutOfOrderRowsKeepTheEvidenceAssetAndFingerprintMapping() throws {
        let photos = evidence(ids: ["camera-B", "camera-A", "camera-C"])
        let results = try parse([
            row(2, ratings: [10, 4, 4, 4, 4], positive: "C的侧光", needsDetail: true),
            row(0, ratings: [6, 8, 8, 10, 8], positive: "B的瞬间"),
            row(1, positive: "A的构图")
        ], evidence: photos)
        XCTAssertEqual(results.map(\.assetID), ["camera-B", "camera-A", "camera-C"])
        for (result, photo) in zip(results, photos) {
            let suggestion = try XCTUnwrap(result.suggestion)
            XCTAssertNil(result.failure)
            XCTAssertEqual(suggestion.sourceFingerprint, photo.input.asset.fingerprint)
            XCTAssertEqual(suggestion.analysis?.coverage, photo.coverage)
            XCTAssertEqual(suggestion.analysis?.perceptualHash, photo.hash)
            XCTAssertEqual(suggestion.analysis?.luminanceVariance, photo.variance)
            XCTAssertEqual(suggestion.analysis?.assessmentMode, "overview")
        }
        XCTAssertEqual(results.map { $0.suggestion?.analysis?.score }, [3.67, 3, 3])
        XCTAssertTrue(results[0].suggestion?.reason.contains("B的瞬间") == true)
        XCTAssertTrue(results[1].suggestion?.reason.contains("A的构图") == true)
        XCTAssertTrue(results[2].suggestion?.reason.contains("C的侧光") == true)
        XCTAssertEqual(results[2].suggestion?.analysis?.reviewRecommended, true)
    }

    func testDirectArrayAndFencedArrayKeepPhotoIdentityAndReviewChecks() throws {
        let photos = evidence(ids: ["first", "second"])
        let rows = [row(1, positive: "逆光", needsDetail: true), row(0, positive: "层次")]
        let json = String(decoding: try JSONSerialization.data(withJSONObject: rows), as: UTF8.self)
        let wrapped = try parse(rows, evidence: photos)
        for text in [json, "```json\n\(json)\n```", "  ```JSON\r\n\(json)\r\n```\n"] {
            let results = try CullingAutoAnalyzer.parsePhotoBatch(text, evidence: photos, modelID: "synthetic-model")
            XCTAssertEqual(results.map(\.assetID), ["first", "second"])
            XCTAssertEqual(results.map { $0.suggestion?.reason }, wrapped.map { $0.suggestion?.reason })
            XCTAssertEqual(results.map { $0.suggestion?.analysis }, wrapped.map { $0.suggestion?.analysis })
            XCTAssertNotNil(pendingIssue(results[1]))
        }
        for text in ["\(json) extra", "explanation \(json)", "```json\n\(json)", String(json.dropLast()),
                     "\(json)\n\(json)", "```json\n\(json)\n```\n```\n\(json)\n```",
                     String(repeating: " ", count: 131_072) + json, "[" + String(repeating: "0,", count: 16) + "0]"] {
            XCTAssertThrowsError(try CullingAutoAnalyzer.parsePhotoBatch(text, evidence: photos, modelID: "synthetic-model"))
        }
        let duplicate = try JSONSerialization.data(withJSONObject: rows + [["i": 0]])
        let result = try CullingAutoAnalyzer.parsePhotoBatch(String(decoding: duplicate, as: UTF8.self),
            evidence: photos, modelID: "synthetic-model")
        assertFailure(result[0])
        assertSuccess(result[1])
    }

    func testMissingAndDuplicateRowsFailOnlyTheirOwnAssets() throws {
        let photos = evidence(ids: ["zero", "one", "two"])
        let missing = try parse([row(2), row(0)], evidence: photos)
        assertSuccess(missing[0]); assertFailure(missing[1]); assertSuccess(missing[2])
        let duplicate = try parse([row(0), row(1), row(1), row(2)], evidence: photos)
        assertSuccess(duplicate[0]); assertFailure(duplicate[1]); assertSuccess(duplicate[2])
        let malformedDuplicate = try parse([row(0), row(1), ["i": 1], row(2)], evidence: photos)
        assertSuccess(malformedDuplicate[0]); assertFailure(malformedDuplicate[1]); assertSuccess(malformedDuplicate[2])
    }

    func testInvalidDimensionsFailOnlyTheAffectedRow() throws {
        let photos = evidence(ids: ["bad", "good"])
        let invalid: [Any] = [[6, 6], [6, 6, 6, 6, 6, 6], [-1, 6, 6, 6, 6],
                              [11, 6, 6, 6, 6], [5.5, 6, 6, 6, 6], ["6", 6, 6, 6, 6], NSNull()]
        for ratings in invalid {
            let results = try parse([row(0, ratings: ratings), row(1)], evidence: photos)
            assertFailure(results[0]); assertSuccess(results[1])
        }
    }

    func testNonObjectRowsDoNotDiscardValidPhotos() throws {
        let photos = evidence(ids: ["missing", "good"])
        for malformed: Any in [NSNull(), "invalid row", 5] {
            let results = try parse([malformed, row(1)], evidence: photos)
            assertFailure(results[0]); assertSuccess(results[1])
        }
    }

    func testJSONBooleansCannotMasqueradeAsPhotoIndicesOrDimensionNumbers() throws {
        let photos = evidence(ids: ["zero", "one"])
        let falseIndex = try parse([row(false), row(1)], evidence: photos)
        assertFailure(falseIndex[0]); assertSuccess(falseIndex[1])
        let trueIndex = try parse([row(0), row(true)], evidence: photos)
        assertSuccess(trueIndex[0]); assertFailure(trueIndex[1])
        for boolean in [false, true] {
            let results = try parse([row(0, ratings: [boolean, 6, 6, 6, 6]), row(1)], evidence: photos)
            assertFailure(results[0]); assertSuccess(results[1])
        }
    }

    func testNumericDetailFlagsAreNotAcceptedAsJSONBooleans() throws {
        let photos = evidence(ids: ["bad", "good"])
        for flag in [0, 1] {
            let results = try parse([row(0, needsDetail: flag), row(1, needsDetail: true)], evidence: photos)
            assertFailure(results[0]); assertSuccess(results[1])
            XCTAssertEqual(results[1].suggestion?.analysis?.reviewRecommended, true)
        }
    }

    func testEachPhotoUsesItsOwnVisibleDimensionsAndLowScoresNeverMeanReject() throws {
        let dimensions = [[6, 6, 6, 6, 6], [10, 4, 4, 4, 4], [4, 8, 8, 10, 10],
                          [6, 10, 10, 10, 10], [0, 0, 0, 0, 0], [7, 7, 7, 7, 7]]
        let photos = evidence(ids: dimensions.indices.map { "photo-\($0)" })
        let rows = dimensions.enumerated().map { row($0.offset, ratings: $0.element) }
        let results = try parse(rows, evidence: photos)
        XCTAssertEqual(results.map { $0.suggestion?.analysis?.score }, [3, 3, 3.67, 4.33, 0, 3.5])
        XCTAssertEqual(results.map { $0.suggestion?.grade }, [3, 3, 4, 4, 1, 4])
        for (result, raw) in zip(results, dimensions) {
            XCTAssertEqual(result.suggestion?.analysis?.dimensionScores, [0, 2, 4].map { Double(raw[$0]) / 2 })
        }
        let alone = try parse([row(0)], evidence: [photos[0]])
        XCTAssertEqual(alone[0].suggestion?.analysis?.score, results[0].suggestion?.analysis?.score)
        XCTAssertEqual(alone[0].suggestion?.grade, results[0].suggestion?.grade)
    }

    func testHighScoringOverviewsWithoutDoubtDoNotRequestNativeReview() throws {
        let results = try parse([
            row(0, ratings: [7, 7, 7, 7, 7], needsDetail: false),
            row(1, ratings: [9, 9, 9, 9, 9], needsDetail: false),
            row(2, ratings: [6, 6, 6, 6, 6], needsDetail: false)
        ], evidence: evidence(ids: ["preferred", "best", "ordinary"]))
        XCTAssertEqual(results.map { $0.suggestion?.grade }, [4, 5, 3])
        for result in results {
            let report = try XCTUnwrap(result.suggestion?.analysis)
            XCTAssertEqual(report.assessmentMode, "overview")
            XCTAssertFalse(report.reviewRecommended)
            XCTAssertNil(pendingIssue(result))
        }
    }

    func testExplicitTechnicalDoubtsQueueWithoutRelyingOnFlagOrGrade() throws {
        let results = try parse([
            row(0, ratings: [2, 2, 2, 2, 2], negative: "主体疑似失焦"),
            row(1, ratings: [8, 8, 8, 8, 8], negative: "人物轮廓疑似微抖"),
            row(2, negative: "疑似闭眼，表情需核对")
        ], evidence: evidence(ids: ["low-focus", "high-shake", "eyes"]))
        XCTAssertEqual(results[0].suggestion?.grade, 1)
        XCTAssertEqual(results[1].suggestion?.grade, 4)
        XCTAssertEqual(results.map { pendingIssue($0)?.title }, ["核对主体对焦", "核对抖动或拖影", "核对眼部状态"])
        for result in results {
            let issue = try XCTUnwrap(pendingIssue(result))
            XCTAssertEqual(issue.severity, "warning")
            XCTAssertEqual(result.suggestion?.analysis?.reviewRecommended, true)
            XCTAssertTrue(issue.detail.contains("原始像素"))
            XCTAssertFalse(issue.detail.contains("首轮完成"))
            XCTAssertFalse(issue.detail.contains("优选"))
        }
    }

    func testLowTechnicalScoreNeedsRelatedVisualEvidence() throws {
        let results = try parse([
            row(0, ratings: [2, 6, 6, 6, 6], negative: "主体偏软"),
            row(1, ratings: [2, 6, 6, 6, 6]),
            row(2, ratings: [2, 6, 6, 6, 6], negative: "构图松散"),
            row(3, negative: "主体偏软"),
            row(4, negative: "疑似主体偏软")
        ], evidence: evidence(ids: ["soft", "unexplained", "composition", "uncertain", "explicit"]))
        XCTAssertNotNil(pendingIssue(results[0]))
        XCTAssertNil(pendingIssue(results[1]))
        XCTAssertNil(pendingIssue(results[2]))
        XCTAssertNil(pendingIssue(results[3]))
        XCTAssertNotNil(pendingIssue(results[4]))
    }

    func testUnrecognizableKeyDetailsRequestSpecificReview() throws {
        let reasons = ["眼部关键细节无法辨认", "主体表情看不清", "招牌文字难以辨认"]
        let results = try parse(reasons.enumerated().map { row($0.offset, negative: $0.element) },
            evidence: evidence(ids: ["eyes", "expression", "sign"]))
        for (result, reason) in zip(results, reasons) {
            let issue = try XCTUnwrap(pendingIssue(result))
            XCTAssertEqual(issue.title, "核对主体关键细节")
            XCTAssertEqual(issue.severity, "warning")
            XCTAssertTrue(issue.detail.contains(reason))
        }
    }

    func testBareModelReviewRequestRemainsVisibleAsUncertainty() throws {
        let result = try parse([row(0, needsDetail: true)], evidence: evidence(ids: ["unexplained"]))[0]
        let issue = try XCTUnwrap(pendingIssue(result))
        XCTAssertEqual(issue.title, "主体关键细节待核对")
        XCTAssertEqual(issue.severity, "warning")
        XCTAssertTrue(issue.detail.contains("未说明具体技术疑点"))
        XCTAssertEqual(result.suggestion?.analysis?.reviewRecommended, true)
    }

    func testStyleBackgroundAndBackViewsAreNotTechnicalDefects() throws {
        let reasons = ["风格化运动模糊", "背景散景模糊", "浅景深背景虚化", "背影看不见脸", "熟睡时闭眼", "有意慢门拖影"]
        for flag in [false, true] {
            let results = try parse(reasons.enumerated().map {
                row($0.offset, ratings: [2, 6, 6, 6, 6], negative: $0.element, needsDetail: flag)
            }, evidence: evidence(ids: reasons.indices.map { "style-\($0)" }))
            for result in results {
                XCTAssertNil(pendingIssue(result))
                XCTAssertEqual(result.suggestion?.analysis?.reviewRecommended, false)
            }
        }
    }

    func testStyleInAnotherClauseDoesNotHideARealTechnicalDoubt() throws {
        let results = try parse([
            row(0, negative: "背景虚化，但主体疑似失焦"),
            row(1, negative: "刻意慢门，主体意外拖影")
        ], evidence: evidence(ids: ["focus", "shake"]))
        XCTAssertEqual(pendingIssue(results[0])?.title, "核对主体对焦")
        XCTAssertEqual(pendingIssue(results[1])?.title, "核对抖动或拖影")
    }

    func testNegatedTechnicalProblemsDoNotTriggerKeywordFallback() throws {
        let reasons = ["主体未见失焦", "人物没有微抖", "面部没有模糊", "未发现闭眼", "主体并非模糊"]
        let results = try parse(reasons.enumerated().map {
            row($0.offset, ratings: [2, 6, 6, 6, 6], negative: $0.element)
        }, evidence: evidence(ids: reasons.indices.map { "negated-\($0)" }))
        for result in results { XCTAssertNil(pendingIssue(result)) }
    }

    func testRequestHonorsNoAuthenticationAndContainsAtMostEightImages() throws {
        let photos = evidence(ids: (0..<8).map { "photo-\($0)" })
        let resolved = try CullingAutoAnalyzer.resolveEndpoint(endpoint(), apiKey: "unused-old-key")
        let request = try CullingAutoAnalyzer.makeBatchRequest(endpoint: resolved, apiKey: "unused-old-key",
            evidence: photos, purpose: "城市随拍")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("unused-old-key"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.filter { $0["type"] as? String == "image_url" }.count, 8)
        XCTAssertEqual((payload["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        XCTAssertEqual(payload["stream"] as? Bool, false)
        XCTAssertNil(payload["response_format"])
        let instructions = content.compactMap { $0["text"] as? String }.joined(separator: " ")
        for index in 0..<8 { XCTAssertTrue(instructions.contains("照片编号 \(index)。")) }
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("/synthetic/"))

        let bearer = try CullingAutoAnalyzer.resolveEndpoint(endpoint(authentication: .bearer), apiKey: "test-key")
        let authenticated = try CullingAutoAnalyzer.makeBatchRequest(endpoint: bearer, apiKey: " test-key ",
            evidence: [photos[0]], purpose: "")
        XCTAssertEqual(authenticated.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
    }

    func testRequestRejectsEmptyTooManyOrOversizedInputs() throws {
        let resolved = try CullingAutoAnalyzer.resolveEndpoint(endpoint(), apiKey: "")
        let oversized = evidence(ids: ["large"], jpeg: Data(repeating: 1, count: 16 * 1_024 * 1_024 + 1))
        for photos in [[], evidence(ids: (0..<9).map { "photo-\($0)" }), oversized] {
            XCTAssertThrowsError(try CullingAutoAnalyzer.makeBatchRequest(endpoint: resolved, apiKey: "", evidence: photos, purpose: ""))
        }
    }

    func testPublicBatchEntryRejectsInvalidInputsBeforeReadingFilesOrCallingAModel() async throws {
        let analyzer = CullingAutoAnalyzer(endpoint: endpoint(), apiKey: "")
        let one = evidence(ids: ["one"])[0].input
        let video = evidence(ids: ["video"], kind: .video)[0].input
        let invalid: [[CullingAnalysisInput]] = [[], (0..<9).map { evidence(ids: ["photo-\($0)"])[0].input },
            [one, one], [video]]
        for inputs in invalid {
            do { _ = try await analyzer.analyzePhotos(inputs, purpose: ""); XCTFail("Invalid batch must fail before source access") }
            catch let error as CullingAutoAnalysisError {
                guard case .insufficientEvidence = error else { XCTFail("Unexpected error: \(error)"); continue }
            }
        }
    }

    private func parse(_ rows: [Any], evidence: [CullingAutoAnalyzer.BatchEvidence]) throws -> [CullingAnalysisResult] {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: ["items": rows]), as: UTF8.self)
        return try CullingAutoAnalyzer.parsePhotoBatch(text, evidence: evidence, modelID: "synthetic-model")
    }

    private func row(_ index: Any, ratings: Any = [6, 6, 6, 6, 6], positive: String = "前后景关系清楚", negative: String = "",
                     needsDetail: Any = false) -> [String: Any] {
        ["i": index, "p": positive, "n": negative, "r": ratings, "q": needsDetail]
    }

    private func pendingIssue(_ result: CullingAnalysisResult) -> CullingIssue? {
        result.suggestion?.analysis?.issues.first { $0.code == "detail_review_pending" }
    }

    private func endpoint(authentication: ModelAuthentication = .none) -> ModelEndpoint {
        ModelEndpoint(transport: .openAIChatCompletion, endpointURL: URL(string: "http://127.0.0.1:1/chat"),
                      modelID: "synthetic-model", authentication: authentication)
    }

    private func evidence(ids: [String], jpeg: Data = Data([0xff, 0xd8, 0xff, 0xd9]),
                          kind: MediaKind = .image) -> [CullingAutoAnalyzer.BatchEvidence] {
        ids.enumerated().map { index, id in
            let path = "/synthetic/\(id).jpg"
            let asset = MediaAssetRecord(id: id, rootID: "synthetic", relativePath: "\(id).jpg", standardizedPath: path,
                fileSize: 4, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0,
                videoTrackCount: 0, audioTrackCount: 0, isPlayable: true, fingerprint: "fingerprint-\(id)",
                status: .ready, errorMessage: nil, firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1),
                mediaKind: kind, pixelWidth: 800, pixelHeight: 600)
            return CullingAutoAnalyzer.BatchEvidence(input: CullingAnalysisInput(asset: asset, url: URL(fileURLWithPath: path)),
                jpeg: jpeg, hash: UInt64(index + 10), variance: Double(index + 1) / 100, coverage: "coverage-\(id)")
        }
    }

    private func assertSuccess(_ result: CullingAnalysisResult, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNotNil(result.suggestion, file: file, line: line)
        XCTAssertNil(result.failure, file: file, line: line)
    }

    private func assertFailure(_ result: CullingAnalysisResult, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(result.suggestion, file: file, line: line)
        XCTAssertNotNil(result.failure, file: file, line: line)
    }
}
