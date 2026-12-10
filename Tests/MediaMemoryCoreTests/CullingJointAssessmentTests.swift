import CoreGraphics
import Foundation
import ImageIO
@testable import MediaMemoryCore
import UniformTypeIdentifiers
import XCTest

final class CullingJointAssessmentTests: XCTestCase, @unchecked Sendable {
    func testAliasesMapOutOfOrderScoresWithoutRelativeWinnerInflation() throws {
        let photos = evidence(["left", "right"])
        let text = try json([
            "primaryCandidates": ["p2"],
            "photoScores": [row("p2", ratings: [2, 8, 2, 8, 2]), row("p1", ratings: [0, 8, 0, 8, 0])]
        ])
        let results = CullingAutoAnalyzer.parseJointScores(text, evidence: photos,
            aliases: ["left": "p1", "right": "p2"], modelID: "fixture")
        XCTAssertEqual(results.map(\.assetID), ["left", "right"])
        XCTAssertEqual(results.map { $0.suggestion?.analysis?.score }, [0, 1])
        XCTAssertEqual(results.map { $0.suggestion?.grade }, [1, 1], "A relative winner may still have a low absolute grade")
        for (result, photo) in zip(results, photos) {
            let suggestion = try XCTUnwrap(result.suggestion)
            XCTAssertNil(result.failure)
            XCTAssertEqual(suggestion.sourceFingerprint, photo.input.asset.fingerprint)
            XCTAssertEqual(suggestion.analysis?.engineVersion, CullingAutoAnalyzer.jointEngineVersion)
            XCTAssertEqual(suggestion.analysis?.coverage, photo.coverage)
            XCTAssertEqual(suggestion.analysis?.perceptualHash, photo.hash)
        }
    }

    func testMissingDuplicateUnknownAndMalformedScoreRowsFailOnlyTheirAssets() throws {
        let photos = evidence(["a", "b", "c"])
        let aliases = ["a": "p1", "b": "p2", "c": "p3"]
        let cases: [[Any]] = [
            [row("p3"), row("p1")],
            [row("p1"), row("p2"), row("p2"), row("p3")],
            [row("p1"), row("foreign"), row("p3"), NSNull()],
            [row("p1"), row("p2", ratings: [true, 6, 6, 6, 6]), row("p3")],
            [row("p1"), row("p2", flag: 1), row("p3")]
        ]
        for rows in cases {
            let results = CullingAutoAnalyzer.parseJointScores(try json(["photoScores": rows]),
                evidence: photos, aliases: aliases, modelID: "fixture")
            XCTAssertNotNil(results[0].suggestion)
            XCTAssertNil(results[1].suggestion)
            XCTAssertNotNil(results[1].failure)
            XCTAssertNotNil(results[2].suggestion)
        }
    }

    func testNoScoreEvidenceIgnoresUnsolicitedScoresAndRequestHasExplicitSubset() throws {
        XCTAssertTrue(CullingAutoAnalyzer.parseJointScores("malformed", evidence: [], aliases: [:], modelID: "fixture").isEmpty)
        let stamps = ["a", "b"].map { CullingComparisonImageStamp(assetID: $0, renderingRevision: "r", pixelDigest: $0) }
        let request = CullingComparisonRequest(memberIDs: ["a", "b"], aliases: ["a": "p1", "b": "p2"],
            mode: .decide, images: stamps, contextRevision: "test", scoringIDs: ["b"])
        let endpoint = try CullingAutoAnalyzer.resolveEndpoint(endpoint("valid"), apiKey: "")
        let transport = try CullingComparisonService.makeRequest(request,
            pictures: stamps.map { .init(jpeg: Data([1, 2, 3]), stamp: $0) }, purpose: "fixture", endpoint: endpoint, apiKey: "")
        let body = try XCTUnwrap(transport.httpBody)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertEqual(root["max_tokens"] as? Int, 2368)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("评分ID：p2。"))
        let comparisonOnly = CullingComparisonRequest(memberIDs: request.memberIDs, aliases: request.aliases,
            mode: request.mode, images: stamps, contextRevision: request.contextRevision)
        XCTAssertEqual(request.evidenceRevision, comparisonOnly.evidenceRevision,
            "Sharing scores must not invalidate the second comparison vote over the same pixels")
        XCTAssertNotEqual(request.requestKey, comparisonOnly.requestKey)
        let pure = try CullingComparisonService.makeRequest(comparisonOnly,
            pictures: stamps.map { .init(jpeg: Data([1, 2, 3]), stamp: $0) }, purpose: "fixture", endpoint: endpoint, apiKey: "")
        let pureRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(pure.httpBody)) as? [String: Any])
        let pureMessages = try XCTUnwrap(pureRoot["messages"] as? [[String: Any]])
        // The compact prompt failed a real-photo quality gate. Keep the
        // established observation contract even when no new scores are needed.
        XCTAssertEqual(pureMessages[0]["content"] as? String,
            CullingComparisonService.systemPrompt + "\n" + CullingAutoAnalyzer.jointAssessmentInstructions)
    }

    func testServiceScoresOnFirstObservationOnlyAndCompletesInTwoRequests() async throws {
        let directory = try Directory()
        let inputs = try syntheticInputs(directory.url)
        let service = CullingComparisonService(endpoint: endpoint("valid"), apiKey: "", session: session())
        let initial = try run(inputs)
        let ids = Set(inputs.map { $0.asset.id })
        let capture = JointDispatchCapture()
        let first = try await service.advance(run: initial, inputs: inputs, purpose: "fixture", scoringIDs: ids,
            willDispatch: { await capture.record($0) })
        XCTAssertEqual(first.records.count, 1)
        XCTAssertEqual(first.latestAnalysisResults?.count, 2)
        XCTAssertTrue(first.latestAnalysisResults?.allSatisfy { $0.suggestion != nil && $0.failure == nil } == true)
        XCTAssertEqual(Set(first.attemptedScoringIDs ?? []), ids)
        let restarted = try JSONDecoder().decode(CullingComparisonRun.self, from: JSONEncoder().encode(first))
        // Deliberately pass the same IDs again; the persisted journal must prevent rescore.
        let second = try await service.advance(run: restarted, inputs: inputs, purpose: "fixture", scoringIDs: ids,
            willDispatch: { await capture.record($0) })
        let dispatched = await capture.runs
        XCTAssertEqual(dispatched.count, 2)
        XCTAssertEqual(Set(dispatched[0].pendingRequest?.scoringIDs ?? []), ids)
        XCTAssertTrue(dispatched[1].pendingRequest?.scoringIDs?.isEmpty ?? true)
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.usedRequests, 2)
        XCTAssertTrue(second.latestAnalysisResults?.isEmpty == true)
        XCTAssertEqual(second.primaryCandidates, ["0"])
        XCTAssertEqual(second.replacementEdges.count, 1)
    }

    func testExistingScoresRequireNoScoreOutputAndStillCompleteComparison() async throws {
        let directory = try Directory()
        let inputs = try syntheticInputs(directory.url)
        let service = CullingComparisonService(endpoint: endpoint("valid"), apiKey: "", session: session())
        let first = try await service.advance(run: run(inputs), inputs: inputs, purpose: "fixture", willDispatch: { dispatched in
            XCTAssertTrue(dispatched.pendingRequest?.scoringIDs?.isEmpty ?? true)
        })
        let second = try await service.advance(run: first, inputs: inputs, purpose: "fixture", willDispatch: { dispatched in
            XCTAssertTrue(dispatched.pendingRequest?.scoringIDs?.isEmpty ?? true)
        })
        XCTAssertEqual(second.status, .completed)
        XCTAssertTrue(first.latestAnalysisResults?.isEmpty == true)
        XCTAssertTrue(second.latestAnalysisResults?.isEmpty == true)
        XCTAssertTrue(second.attemptedScoringIDs?.isEmpty ?? true)
    }

    func testValidScoresSurviveInvalidComparisonAndInvalidScoresPreserveComparison() async throws {
        let directory = try Directory()
        let inputs = try syntheticInputs(directory.url)
        let ids = Set(inputs.map { $0.asset.id })
        let badComparison = CullingComparisonService(endpoint: endpoint("bad-comparison"), apiKey: "", session: session())
        let scores = try await badComparison.advance(run: run(inputs), inputs: inputs, purpose: "fixture", scoringIDs: ids,
            willDispatch: { _ in })
        XCTAssertEqual(scores.status, .failed)
        XCTAssertEqual(scores.usedRequests, 1)
        XCTAssertTrue(scores.records.isEmpty)
        XCTAssertEqual(scores.latestAnalysisResults?.compactMap(\.suggestion).count, 2)

        let badScore = CullingComparisonService(endpoint: endpoint("bad-score"), apiKey: "", session: session())
        let comparison = try await badScore.advance(run: run(inputs), inputs: inputs, purpose: "fixture", scoringIDs: ids,
            willDispatch: { _ in })
        XCTAssertEqual(comparison.records.count, 1)
        XCTAssertEqual(comparison.latestAnalysisResults?.compactMap(\.suggestion).count, 1)
        XCTAssertEqual(comparison.latestAnalysisResults?.filter { $0.failure != nil }.map(\.assetID), ["1"])
        let second = try await badScore.advance(run: comparison, inputs: inputs, purpose: "fixture", scoringIDs: ids,
            willDispatch: { dispatched in XCTAssertTrue(dispatched.pendingRequest?.scoringIDs?.isEmpty ?? true) })
        XCTAssertEqual(second.status, .completed)
    }

    func testJointNativeReviewChangesOnlyTechnicalInputAndPreservesJointProvenance() throws {
        let previous = try technicalBaseline()
        let before = try XCTUnwrap(previous.analysis)
        var result = technicalReply(image: 1)
        result["dimensionScores"] = [0, 0, 0]
        result["photoCalibration"] = ["version": "replacement", "visionScore": -1]
        result["learnedAesthetic"] = ["modelVersion": "replacement", "predictedMean": 0]
        result["grade"] = -1
        let reviewed = try parseTechnical(["technicalReviews": [["id": "p1", "result": result]]], previous: previous)
        let report = try XCTUnwrap(reviewed.analysis)
        XCTAssertEqual(report.dimensionScores, [1, 3.5, 4])
        XCTAssertEqual(report.learnedAesthetic, before.learnedAesthetic)
        XCTAssertEqual(report.photoCalibration, before.photoCalibration)
        XCTAssertEqual(report.overallScore, before.overallScore)
        XCTAssertEqual(report.engineVersion, CullingAutoAnalyzer.jointEngineVersion)
        XCTAssertEqual(report.scoringVersion, CullingScoring.learnedVersion)
        XCTAssertEqual(report.score, try CullingLearnedScoring.score(dimensions: [1, 3.5, 4],
            visionScore: XCTUnwrap(before.photoCalibration).visionScore, learned: XCTUnwrap(before.learnedAesthetic)))
        XCTAssertEqual(reviewed.reason, previous.reason)
        XCTAssertEqual(report.perceptualHash, before.perceptualHash)
        XCTAssertEqual(report.strengths, before.strengths)
        XCTAssertTrue(report.issues.contains { $0.code == "detail_review_confirmed" })
        XCTAssertFalse(report.issues.contains { $0.code == "detail_review_pending" })
    }

    func testJointNativeReviewRejectsAnotherPhotosGlobalImageIndex() throws {
        let previous = try technicalBaseline()
        let before = previous.analysis
        for index in [0, 2, 3, 99] {
            XCTAssertThrowsError(try parseTechnical(["technicalReviews": [["id": "p1", "result": technicalReply(image: index)]]],
                previous: previous), "Only image 1 is this photo's original-pixel crop")
        }
        XCTAssertEqual(previous.analysis, before)
        XCTAssertTrue(previous.analysis?.issues.contains { $0.code == "detail_review_pending" } == true)
    }

    func testJointNativeReviewRejectsDuplicateMissingAndMalformedSidecarsWithoutChangingBaseline() throws {
        let previous = try technicalBaseline()
        let before = previous.analysis
        let row: [String: Any] = ["id": "p1", "result": technicalReply(image: 1)]
        let invalid: [[String: Any]] = [[:], ["technicalReviews": []], ["technicalReviews": [row, row]],
            ["technicalReviews": [["id": "p2", "result": technicalReply(image: 1)]]],
            ["technicalReviews": [["id": "p1", "result": NSNull()]]]]
        for payload in invalid { XCTAssertThrowsError(try parseTechnical(payload, previous: previous)) }
        XCTAssertEqual(previous.analysis, before)
        XCTAssertTrue(previous.analysis?.issues.contains { $0.code == "detail_review_pending" } == true)
    }

    func testServiceReusesNativeComparisonCropsForTechnicalReviewsOnlyOnce() async throws {
        let directory = try Directory()
        let inputs = try syntheticInputs(directory.url)
        var initial = try run(inputs)
        initial.stage = .detail
        initial.detailJob = .init(memberIDs: initial.memberIDs, targets: initial.memberIDs.map {
            .init(id: $0, subject: "人物面部与左眼", region: [0.2, 0.2, 0.2, 0.2])
        })
        var reviews: [String: CullingSuggestion] = [:]
        for input in inputs {
            var previous = try technicalBaseline()
            previous.sourceFingerprint = input.asset.fingerprint
            reviews[input.asset.id] = previous
        }
        let service = CullingComparisonService(endpoint: endpoint("native-review"), apiKey: "", session: session())
        let capture = JointDispatchCapture()
        let first = try await service.advance(run: initial, inputs: inputs, purpose: "fixture", technicalReviews: reviews,
            willDispatch: { await capture.record($0) })
        XCTAssertEqual(first.records.count, 1)
        XCTAssertEqual(Set(first.attemptedTechnicalReviewIDs ?? []), Set(initial.memberIDs))
        let results = try XCTUnwrap(first.latestAnalysisResults)
        XCTAssertEqual(results.count, 2)
        for result in results {
            let suggestion = try XCTUnwrap(result.suggestion)
            XCTAssertEqual(suggestion.analysis?.dimensionScores, [1, 3.5, 4])
            XCTAssertEqual(suggestion.analysis?.engineVersion, CullingAutoAnalyzer.jointEngineVersion)
            XCTAssertEqual(suggestion.analysis?.learnedAesthetic, reviews[result.assetID]?.analysis?.learnedAesthetic)
            XCTAssertTrue(suggestion.analysis?.issues.contains { $0.code == "detail_review_confirmed" } == true)
        }
        let resumed = try JSONDecoder().decode(CullingComparisonRun.self, from: JSONEncoder().encode(first))
        let second = try await service.advance(run: resumed, inputs: inputs, purpose: "fixture", technicalReviews: reviews,
            willDispatch: { await capture.record($0) })
        let dispatched = await capture.runs
        XCTAssertEqual(dispatched.count, 2)
        let firstRequest = try XCTUnwrap(dispatched[0].pendingRequest)
        let secondRequest = try XCTUnwrap(dispatched[1].pendingRequest)
        XCTAssertEqual(firstRequest.images.count, 4)
        XCTAssertEqual(firstRequest.images.filter(\.sourcePixelDetail).count, 2)
        XCTAssertEqual(Set(firstRequest.technicalReviewRevisions?.keys.map { $0 } ?? []), Set(initial.memberIDs))
        XCTAssertTrue(secondRequest.technicalReviewRevisions?.isEmpty ?? true)
        XCTAssertEqual(firstRequest.evidenceRevision, secondRequest.evidenceRevision)
        XCTAssertEqual(second.status, .completed)
        XCTAssertEqual(second.usedRequests, 2)
        XCTAssertTrue(second.latestAnalysisResults?.isEmpty == true)
    }

    private func parseTechnical(_ payload: [String: Any], previous: CullingSuggestion) throws -> CullingSuggestion {
        try CullingAutoAnalyzer.parseJointTechnicalReview(json(payload), alias: "p1", asset: evidence(["photo"])[0].input.asset,
            previous: previous, evidence: technicalEvidence(), modelID: "fixture")
    }
    private func technicalBaseline() throws -> CullingSuggestion {
        let dimensions: [Double] = [3, 3.5, 4]
        let calibration = CullingPhotoCalibration(visionScore: 0.65)
        let overall = try CullingScoring.overallScore(from: calibration)
        let score = try CullingScoring.score(for: dimensions, overallScore: overall, scoringVersion: CullingScoring.photoVersion)
        let previous = CullingSuggestion(sourceFingerprint: "source-photo", grade: try CullingScoring.grade(for: score),
            reason: "人物姿态自然，但疑似人物面部失焦", method: "synthetic joint",
            analysis: .init(score: score, confidence: 0.7, issues: [
                .init(code: "detail_review_pending", title: "技术疑点待原尺寸复核", detail: "需要核对原始像素", severity: "warning", confidence: 0.6),
                .init(code: "editorial_limitation", title: "成片限制", detail: "疑似人物面部失焦，需核对眼眶边缘。",
                    severity: "info", confidence: 0.7, region: [0.2, 0.2, 0.2, 0.2])
            ], strengths: ["人物姿态自然"], ranges: [], reviewRecommended: true, coverage: "joint overview",
                engineVersion: CullingAutoAnalyzer.jointEngineVersion, perceptualHash: 17, luminanceVariance: 0.12,
                dimensionScores: dimensions, assessmentMode: "overview", photoCalibration: calibration,
                overallScore: overall, scoringVersion: CullingScoring.photoVersion))
        return try CullingAutoAnalyzer.applyingLearnedAesthetic(previous,
            learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 0.7))
    }
    private func technicalReply(image: Int) -> [String: Any] {
        ["confirmed": true, "technical": 2, "confidence": 0.94, "reason": "原尺寸眼眶边缘与睫毛纹理无法分辨。",
         "checks": [["image": image, "subject": "人物面部与左眼", "region": [0.2, 0.2, 0.2, 0.2], "kind": "focus",
             "result": "defect", "confidence": 0.94, "detail": "眼眶与睫毛边缘融合，缺少可辨细节。", "resolves": [1]]]]
    }
    private func technicalEvidence() -> CullingAutoAnalyzer.Evidence {
        let metrics = CullingImageMetrics(measuredWidth: 512, measuredHeight: 512, meanLuminance: 0.5,
            shadowFraction: 0.1, highlightFraction: 0.1, laplacianVariance: 30, edgeDensity: 0.2)
        let images: [CullingAutoAnalyzer.EvidenceImage] = (0..<4).map { index in
            // Keep global image numbering. The other photo's native crop at 3
            // must not serve as evidence for this photo, even at the same region.
            .init(jpeg: Data([1]), label: "global image \(index)", timeMS: nil,
                region: index % 2 == 1 ? [0.1, 0.1, 0.5, 0.5] : nil,
                sourcePixelDetail: index == 1, metrics: metrics)
        }
        return .init(images: images, facts: "synthetic", coverage: "shared native crops", nativeDetails: true,
            perceptualHash: 999, luminanceVariance: 0.9, aestheticScore: -0.8)
    }

    private func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }
    private func row(_ id: String, ratings: Any = [6, 6, 6, 6, 6], flag: Any = false) -> [String: Any] {
        ["id": id, "p": "主体完整", "n": "", "r": ratings, "q": flag]
    }
    private func evidence(_ ids: [String]) -> [CullingAutoAnalyzer.BatchEvidence] {
        ids.enumerated().map { index, id in
            let url = URL(fileURLWithPath: "/synthetic/\(id).png")
            let asset = MediaAssetRecord(id: id, rootID: "synthetic", relativePath: url.lastPathComponent,
                standardizedPath: url.path, fileSize: 100, modificationDate: Date(timeIntervalSince1970: 1),
                durationMS: 0, videoTrackCount: 0, audioTrackCount: 0, isPlayable: true,
                fingerprint: "source-\(id)", status: .ready, errorMessage: nil,
                firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: .image)
            return .init(input: .init(asset: asset, url: url), jpeg: Data([1]), hash: UInt64(index), variance: 0.1,
                coverage: "coverage-\(id)")
        }
    }
    private func run(_ inputs: [CullingComparisonInput]) throws -> CullingComparisonRun {
        try .init(scopeRevision: "joint-test", memberIDs: inputs.map { $0.asset.id },
            sourceFingerprints: Dictionary(uniqueKeysWithValues: inputs.map { ($0.asset.id, $0.asset.fingerprint) }))
    }
    private func endpoint(_ path: String) -> ModelEndpoint {
        .init(transport: .openAIChatCompletion, endpointURL: URL(string: "http://127.0.0.1:1/\(path)"),
            modelID: "synthetic-joint", authentication: .none)
    }
    private func session() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [JointURLProtocol.self]
        return URLSession(configuration: configuration)
    }
    private func syntheticInputs(_ directory: URL) throws -> [CullingComparisonInput] {
        try (0..<2).map { index in
            let url = directory.appendingPathComponent("\(index).png")
            let context = try XCTUnwrap(CGContext(data: nil, width: 256, height: 192, bitsPerComponent: 8,
                bytesPerRow: 1024, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(CGColor(red: 0.2, green: CGFloat(index) * 0.4, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 256, height: 192))
            context.setFillColor(CGColor(red: 0.8, green: 0.6, blue: 0.1, alpha: 1))
            context.fillEllipse(in: CGRect(x: 40, y: 40, width: 90, height: 90))
            let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
            XCTAssertTrue(CGImageDestinationFinalize(destination))
            let snapshot = try FileFingerprint.snapshot(for: url)
            let asset = MediaAssetRecord(id: String(index), rootID: "synthetic", relativePath: url.lastPathComponent,
                standardizedPath: url.path, fileSize: snapshot.fileSize, modificationDate: snapshot.modificationDate,
                durationMS: 0, videoTrackCount: 0, audioTrackCount: 0, isPlayable: true,
                fingerprint: try FileFingerprint.lightFingerprint(for: url, snapshot: snapshot), status: .ready,
                errorMessage: nil, firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: .image)
            return .init(asset: asset, url: url)
        }
    }
    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("CullingJointTests-" + UUID().uuidString)
        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }
}

private actor JointDispatchCapture {
    var runs: [CullingComparisonRun] = []
    func record(_ run: CullingComparisonRun) { runs.append(run) }
}

private final class JointURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let body = try XCTUnwrap(Self.body(request))
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
            let messages = try XCTUnwrap(root["messages"] as? [[String: Any]])
            let parts = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
            let text = parts.compactMap { $0["text"] as? String }
            let instruction = try XCTUnwrap(text.first)
            let labels = text.filter { $0.hasPrefix("证据图") }
            let refs = ["p1", "p2"].compactMap { id -> CullingComparisonEvidenceReference? in
                guard let index = labels.firstIndex(where: { $0.contains("ID=\(id)；") }) else { return nil }
                return .init(id: id, imageIndex: index, region: [0, 0, 1, 1])
            }
            let comparison = CullingComparisonResponse(schemaVersion: request.url?.lastPathComponent == "bad-comparison" ? 99 : 1,
                inputIDs: ["p1", "p2"], assessments: ["p1", "p2"].map { .init(id: $0) }, primaryCandidates: ["p1"],
                relations: [.init(a: "p1", b: "p2", verdict: .preferred, preferredID: "p1", substitutable: .yes,
                    evidenceRefs: refs, reason: "主体更完整")])
            var result = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(comparison)) as? [String: Any])
            if let range = instruction.range(of: "评分ID：") {
                let aliases = instruction[range.upperBound...].prefix { $0 != "。" }.split(separator: ",").map(String.init)
                result["photoScores"] = aliases.map { alias -> [String: Any] in
                    let ratings: [Int] = request.url?.lastPathComponent == "bad-score" && alias == "p2" ? [11, 6, 6, 6, 6] : [6, 6, 6, 6, 6]
                    return ["id": alias, "p": "主体完整", "n": "", "r": ratings, "q": false]
                }
            }
            if request.url?.lastPathComponent == "native-review" {
                result["technicalReviews"] = ["p1", "p2"].compactMap { alias -> [String: Any]? in
                    guard text.contains(where: { $0.hasPrefix("仅核对ID=\(alias)：") }),
                          let index = labels.firstIndex(where: { $0.contains("ID=\(alias)；") && $0.contains("原尺寸细节=true") }) else { return nil }
                    return ["id": alias, "result": ["confirmed": true, "technical": 2, "confidence": 0.94,
                        "reason": "原尺寸眼眶边缘与睫毛纹理无法分辨。",
                        "checks": [["image": index, "subject": "人物面部与左眼", "region": [0.2, 0.2, 0.2, 0.2],
                            "kind": "focus", "result": "defect", "confidence": 0.94,
                            "detail": "眼眶与睫毛边缘融合，缺少可辨细节。", "resolves": [1]]]]]
                }
            }
            let content = String(decoding: try JSONSerialization.data(withJSONObject: result), as: UTF8.self)
            let payload: [String: Any] = ["choices": [["message": ["content": content], "finish_reason": "stop"]]]
            let response = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil))
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try JSONSerialization.data(withJSONObject: payload))
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
    private static func body(_ request: URLRequest) -> Data? {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open(); defer { stream.close() }
        var result = Data(), buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count >= 0 else { return nil }
            if count == 0 { break }
            result.append(contentsOf: buffer.prefix(count))
        }
        return result
    }
}
