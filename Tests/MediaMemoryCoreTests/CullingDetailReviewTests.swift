import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingDetailReviewTests: XCTestCase, @unchecked Sendable {
    func testOutOfCropTransportEvidenceBecomesInconclusiveWithoutChangingLearnedScores() async throws {
        let original = try learnedPrevious()
        let before = try XCTUnwrap(original.analysis)
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let endpoint = try resolved(path: "outside-crop/\(UUID().uuidString)")
        let result = try await CullingAutoAnalyzer.performDetailReview(asset: asset(), previous: original,
            evidence: evidence(), purpose: "", endpoint: endpoint, apiKey: "", session: session)
        let report = try XCTUnwrap(result.analysis)
        assertInconclusive(result, comparedWith: original)
        XCTAssertEqual(report.dimensionScores, before.dimensionScores)
        XCTAssertEqual(report.learnedAesthetic, before.learnedAesthetic)
        XCTAssertEqual(report.overallScore, before.overallScore)
        XCTAssertEqual(report.scoringVersion, before.scoringVersion)
        XCTAssertEqual(report.score, before.score)
        XCTAssertEqual(result.grade, original.grade)
        XCTAssertEqual(result.reason, original.reason)
        XCTAssertEqual(report.strengths, before.strengths)
        XCTAssertTrue(report.reviewRecommended)
        XCTAssertEqual(report.issues.filter { $0.code.hasPrefix("detail_review_") }.map(\.code),
                       ["detail_review_inconclusive"], "Unprovided crop evidence cannot become a confirmed finding or defect")
        XCTAssertEqual(DetailReviewProtocol.requests.count(for: endpoint.url.path), 1)
    }

    func testLearnedPhotoReviewChangesOnlyTechnicalInputAndPreservesWholeImagePrediction() throws {
        let original = try learnedPrevious()
        let before = try XCTUnwrap(original.analysis)
        var response = reply(technical: 2, checks: [check(result: "defect")])
        response["learnedAesthetic"] = ["modelVersion": "replacement", "predictedMean": 0]
        response["score"] = 0; response["grade"] = -1
        response["photoCalibration"] = ["version": "replacement", "visionScore": -1]
        response["dimensionScores"] = [0, 0, 0]
        let result = try parse(response, previous: original)
        let report = try XCTUnwrap(result.analysis)
        let expected = try CullingLearnedScoring.score(dimensions: [1, 3.5, 4],
            visionScore: XCTUnwrap(before.photoCalibration).visionScore, learned: XCTUnwrap(before.learnedAesthetic))
        XCTAssertEqual(report.dimensionScores, [1, 3.5, 4])
        XCTAssertEqual(report.learnedAesthetic, before.learnedAesthetic)
        XCTAssertEqual(report.photoCalibration, before.photoCalibration)
        XCTAssertEqual(report.overallScore, before.overallScore)
        XCTAssertEqual(report.scoringVersion, CullingScoring.learnedVersion)
        XCTAssertEqual(report.score, expected)
        XCTAssertLessThan(report.score, before.score)
        XCTAssertNotEqual(report.score, try CullingScoring.score(for: [1, 3.5, 4],
            overallScore: before.overallScore, scoringVersion: CullingScoring.photoVersion))
        XCTAssertEqual(result.grade, try CullingScoring.grade(for: expected))
        XCTAssertEqual(result.reason, original.reason)
        XCTAssertEqual(report.strengths, before.strengths)
        XCTAssertEqual(report.perceptualHash, before.perceptualHash)
        XCTAssertEqual(report.luminanceVariance, before.luminanceVariance)
        XCTAssertTrue(report.issues.contains { $0.code == "detail_review_confirmed" })
        XCTAssertFalse(report.issues.contains { $0.code == "detail_review_pending" })
        XCTAssertEqual(original.analysis, before)
    }

    func testLearnedPhotoWeakEvidenceAndTransportFailureDoNotReplaceTheWholeImageSignal() async throws {
        let original = try learnedPrevious()
        let before = try XCTUnwrap(original.analysis)
        for response in [reply(confirmed: false, technical: 10), reply(technical: 0, confidence: 0.7)] {
            let result = try parse(response, previous: original)
            assertInconclusive(result, comparedWith: original)
            XCTAssertEqual(result.analysis?.learnedAesthetic, before.learnedAesthetic)
            XCTAssertEqual(result.analysis?.scoringVersion, CullingScoring.learnedVersion)
        }
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let unused = try resolved(path: "confirmed/\(UUID().uuidString)")
        let noNative = try await CullingAutoAnalyzer.performDetailReview(asset: asset(), previous: original,
            evidence: evidence(native: false), purpose: "", endpoint: unused, apiKey: "", session: session)
        assertInconclusive(noNative, comparedWith: original)
        XCTAssertEqual(noNative.analysis?.learnedAesthetic, before.learnedAesthetic)
        XCTAssertEqual(noNative.analysis?.scoringVersion, CullingScoring.learnedVersion)
        XCTAssertEqual(DetailReviewProtocol.requests.count(for: unused.url.path), 0)

        let denied = try resolved(path: "denied/\(UUID().uuidString)")
        do {
            _ = try await CullingAutoAnalyzer.performDetailReview(asset: asset(), previous: original,
                evidence: evidence(), purpose: "", endpoint: denied, apiKey: "", session: session)
            XCTFail("A failed technical review must not produce a replacement learned report")
        } catch let error as CullingAutoAnalysisError {
            guard case .unauthorized = error else { return XCTFail("Wrong error") }
        }
        XCTAssertEqual(DetailReviewProtocol.requests.count(for: denied.url.path), 1)
        XCTAssertEqual(original.analysis, before)
    }

    func testConfirmedReviewChangesOnlyTechnicalDimensionAndRetainsOriginalCalibration() throws {
        let original = try previous()
        let result = try parse(reply(technical: 2, checks: [check(result: "defect")]), previous: original)
        let before = try XCTUnwrap(original.analysis)
        let report = try XCTUnwrap(result.analysis)
        XCTAssertEqual(report.dimensionScores, [1, 4, 3.5, 4, 4])
        XCTAssertEqual(report.photoCalibration, before.photoCalibration)
        XCTAssertEqual(report.score, 3.35)
        XCTAssertEqual(report.overallScore, before.overallScore)
        XCTAssertEqual(report.scoringVersion, CullingScoring.version)
        XCTAssertEqual(result.grade, 3)
        XCTAssertEqual(report.perceptualHash, before.perceptualHash)
        XCTAssertEqual(report.luminanceVariance, before.luminanceVariance)
        XCTAssertEqual(result.reason, original.reason)
        XCTAssertEqual(report.strengths, before.strengths)
        XCTAssertTrue(report.issues.contains(before.issues[2]))
        XCTAssertFalse(report.issues.contains { $0.code == "detail_review_pending" })
        XCTAssertTrue(report.issues.contains { $0.code == "detail_review_confirmed" })
        XCTAssertEqual(report.issues.first?.code, "detail_review_focus")
        XCTAssertTrue(report.issues.first?.title.contains("人物面部") == true)
        XCTAssertEqual(report.assessmentMode, "native")
        XCTAssertTrue(report.coverage.contains(before.coverage))
        XCTAssertTrue(report.coverage.contains("合成原尺寸裁块"))
        XCTAssertTrue(report.reviewRecommended)
        XCTAssertEqual(original.analysis?.dimensionScores?.first, 3)
    }

    func testNewPhotoReviewPreservesAllNonTechnicalInputsAndUsesFourItemMean() throws {
        var original = try previous()
        original.analysis?.dimensionScores = [3, 3.5, 4]
        original.analysis?.scoringVersion = CullingScoring.photoVersion
        original.analysis?.score = 3.53
        original.grade = 4
        let result = try parse(reply(technical: 2, checks: [check(result: "defect")]), previous: original)
        let report = try XCTUnwrap(result.analysis)
        XCTAssertEqual(report.dimensionScores, [1, 3.5, 4])
        XCTAssertEqual(report.overallScore, 3.6)
        XCTAssertEqual(report.photoCalibration, original.analysis?.photoCalibration)
        XCTAssertEqual(report.scoringVersion, CullingScoring.photoVersion)
        XCTAssertEqual(report.score, 3.03)
        XCTAssertEqual(result.grade, 3)
        XCTAssertEqual(result.reason, original.reason)
        XCTAssertFalse(report.issues.contains { $0.code == "detail_review_pending" })
        XCTAssertTrue(report.issues.contains { $0.code == "detail_review_confirmed" })
    }

    func testClearReviewReplacesCoveredDoubtAndClearsPendingOnlyHumanReviewReason() throws {
        let original = try previous()
        let result = try parse(reply(), previous: original)
        let report = try XCTUnwrap(result.analysis)
        XCTAssertEqual(report.score, original.analysis?.score)
        XCTAssertEqual(result.grade, original.grade)
        XCTAssertEqual(result.reason, original.reason)
        XCTAssertFalse(report.reviewRecommended)
        XCTAssertFalse(report.issues.contains { $0.detail.contains("疑似人物面部失焦") })
        XCTAssertTrue(report.issues.contains { $0.detail == "背景线条分散注意力。" })
        XCTAssertEqual(report.issues.first?.code, "detail_review_focus")
        XCTAssertEqual(report.issues.first?.title, "人物面部与左眼：边缘可辨")
        XCTAssertFalse(report.issues.contains { $0.code == "detail_review_pending" })
    }

    func testUnresolvedWarningsExplicitReviewReasonsAndPriorXRemainReviewable() throws {
        var warning = try previous()
        warning.analysis?.issues.append(CullingIssue(code: "color_uncertain", title: "色彩待核对",
            detail: "主体肤色色调需人工确认。", severity: "warning", confidence: 0.7))
        XCTAssertEqual(try parse(reply(), previous: warning).analysis?.reviewRecommended, true)

        var explicit = try previous()
        explicit.analysis?.issues.removeAll { $0.code == "detail_review_pending" }
        // Removing index 0 moves the remaining technical target to index 0.
        XCTAssertEqual(try parse(reply(checks: [check(resolves: [0])]), previous: explicit).analysis?.reviewRecommended, true)

        var rejected = try previous(); rejected.grade = -1
        let preserved = try parse(reply(), previous: rejected)
        XCTAssertEqual(preserved.grade, -1)
        XCTAssertEqual(preserved.analysis?.reviewRecommended, true)
    }

    func testUnconfirmedOrWeakEvidenceLeavesAllScoresAndFinishesWithoutPending() throws {
        let original = try previous()
        let variants: [[String: Any]] = [
            reply(confirmed: false, technical: 10, reason: "裁块未能辨认眼部状态。"),
            reply(technical: 0, confidence: 0.7),
            reply(technical: 0, checks: [check(confidence: 0.6)]),
            reply(technical: 0, checks: [check(result: "uncertain")]),
            reply(technical: nil), reply(checks: [])
        ]
        for variant in variants {
            let result = try parse(variant, previous: original)
            assertInconclusive(result, comparedWith: original)
        }
    }

    func testClothingOrWrongRegionCannotResolveAReportedFaceFocusDoubt() throws {
        let original = try previous()
        for target in [check(subject: "主体衣领"), check(region: [0.45, 0.45, 0.1, 0.1]),
                       check(resolves: []), check(kind: "texture")] {
            assertInconclusive(try parse(reply(technical: 10, checks: [target]), previous: original), comparedWith: original)
        }
        XCTAssertThrowsError(try parse(reply(checks: [check(resolves: [2])]), previous: original))
        XCTAssertThrowsError(try parse(reply(checks: [check(resolves: [999])]), previous: original))
    }

    func testUnavailableNativeEvidenceCannotChangeScoresOrRequestTheModel() async throws {
        let original = try previous()
        let endpoint = try resolved(path: "confirmed/\(UUID().uuidString)")
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let noNative = evidence(native: false)
        let result = try await CullingAutoAnalyzer.performDetailReview(asset: asset(), previous: original,
            evidence: noNative, purpose: "", endpoint: endpoint, apiKey: "", session: session)
        assertInconclusive(result, comparedWith: original)
        XCTAssertEqual(result.analysis?.assessmentMode, "overview")
        XCTAssertEqual(DetailReviewProtocol.requests.count(for: endpoint.url.path), 0)
        XCTAssertTrue(result.method.contains("未调用模型"))
        // A flag alone is not original-pixel evidence.
        let flagOnly = evidence(native: true, nativeImage: false)
        let unchanged = try parse(reply(technical: 10), previous: original, evidence: flagOnly)
        assertInconclusive(unchanged, comparedWith: original)
    }

    func testMalformedModelFieldsAndUnprovidedCropReferencesAreRejected() throws {
        let original = try previous()
        var invalid: [[String: Any]] = []
        for (key, value): (String, Any) in [("confirmed", 1), ("technical", true), ("technical", -1),
            ("technical", 11), ("technical", 6.5), ("confidence", true), ("confidence", 1.1),
            ("confidence", -0.1), ("reason", " "), ("reason", String(repeating: "字", count: 401))] {
            var row = reply(); row[key] = value; invalid.append(row)
        }
        for (key, value): (String, Any) in [("image", true), ("image", 0), ("image", 99),
            ("subject", " "), ("subject", String(repeating: "字", count: 81)),
            ("detail", ""), ("detail", String(repeating: "字", count: 321)), ("confidence", 1.1),
            ("region", [0.2, 0.2, 0.2]), ("region", [-0.1, 0.2, 0.2, 0.2]),
            ("region", [0.2, 0.2, 0.0, 0.2]), ("region", [0.9, 0.2, 0.2, 0.2]),
            ("region", [0.65, 0.65, 0.1, 0.1]), ("region", [true, 0.2, 0.2, 0.2]),
            ("kind", "composition"), ("result", "approved"), ("resolves", [true]), ("resolves", [1, 1])] {
            var bad = check(); bad[key] = value; invalid.append(reply(checks: [bad]))
        }
        invalid.append(reply(checks: [check(), check(), check(), check()]))
        for row in invalid { XCTAssertThrowsError(try parse(row, previous: original)) }
    }

    func testModelCannotReplaceTheOtherDimensionsCalibrationOrOriginalObservations() throws {
        let original = try previous()
        var hostile = reply()
        hostile["dimensionScores"] = [5, 0, 0, 0, 0]
        hostile["r"] = [10, 0, 0, 0, 0]
        hostile["score"] = 0; hostile["grade"] = -1
        hostile["reason"] = "已检查提供的面部区域，边缘清楚。"
        hostile["strengths"] = ["替换原记录"]
        hostile["photoCalibration"] = ["version": "attacker", "visionScore": -1]
        hostile["issues"] = [["code": "delete_everything"]]
        let result = try parse(hostile, previous: original)
        XCTAssertEqual(result.analysis?.dimensionScores, original.analysis?.dimensionScores)
        XCTAssertEqual(result.analysis?.photoCalibration, original.analysis?.photoCalibration)
        XCTAssertEqual(result.analysis?.score, original.analysis?.score)
        XCTAssertEqual(result.grade, original.grade)
        XCTAssertEqual(result.reason, original.reason)
        XCTAssertEqual(result.analysis?.strengths, original.analysis?.strengths)
        XCTAssertFalse(result.analysis?.issues.contains { $0.code == "delete_everything" } == true)
    }

    func testRequestIsScopedToTechnicalEvidenceAndDoesNotSendAnUnusedKey() throws {
        let original = try previous()
        let endpoint = try resolved(path: "request/\(UUID().uuidString)")
        let request = try CullingAutoAnalyzer.makeDetailReviewRequest(endpoint: endpoint, apiKey: "unused-old-key",
            asset: asset(), previous: original, evidence: evidence(), purpose: "街头照片")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertFalse(text.contains("unused-old-key"))
        XCTAssertFalse(text.contains("/synthetic/"))
        XCTAssertFalse(text.contains("photo-aesthetic-blend-v1"))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(payload["response_format"])
        XCTAssertEqual((payload["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        XCTAssertEqual(content.filter { $0["type"] as? String == "image_url" }.count, 2)
        let lead = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(lead.contains("只复核这张照片的T技术维度"))
        XCTAssertTrue(lead.contains("疑点编号1"))
        XCTAssertFalse(lead.contains("背景线条分散注意力"))
        let bearer = try resolved(path: "request", authentication: .bearer)
        let authenticated = try CullingAutoAnalyzer.makeDetailReviewRequest(endpoint: bearer, apiKey: " test-key ",
            asset: asset(), previous: original, evidence: evidence(), purpose: "")
        XCTAssertEqual(authenticated.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
        XCTAssertThrowsError(try CullingAutoAnalyzer.makeDetailReviewRequest(endpoint: endpoint, apiKey: "",
            asset: asset(), previous: original, evidence: evidence(native: false), purpose: ""))
    }

    func testSyntheticTransportUsesTheScopedParserAndPreservesServiceFailures() async throws {
        let original = try previous()
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let endpoint = try resolved(path: "confirmed/\(UUID().uuidString)")
        let result = try await CullingAutoAnalyzer.performDetailReview(asset: asset(), previous: original,
            evidence: evidence(), purpose: "", endpoint: endpoint, apiKey: "unused", session: session)
        XCTAssertEqual(result.analysis?.dimensionScores, original.analysis?.dimensionScores)
        XCTAssertEqual(result.analysis?.photoCalibration, original.analysis?.photoCalibration)
        XCTAssertFalse(result.analysis?.reviewRecommended ?? true)
        XCTAssertEqual(DetailReviewProtocol.requests.count(for: endpoint.url.path), 1)
        let denied = try resolved(path: "denied/\(UUID().uuidString)")
        do {
            _ = try await CullingAutoAnalyzer.performDetailReview(asset: asset(), previous: original,
                evidence: evidence(), purpose: "", endpoint: denied, apiKey: "", session: session)
            XCTFail("Service failure must not be reported as completed review")
        } catch let error as CullingAutoAnalysisError {
            guard case .unauthorized = error else { return XCTFail("Wrong error") }
            XCTAssertFalse(error.localizedDescription.contains("mock-secret"))
        }
    }

    func testPublicEntryRejectsStaleOrNonPhotoBaselinesBeforeReadingMedia() async throws {
        let endpoint = ModelEndpoint(transport: .openAIChatCompletion, endpointURL: URL(string: "http://127.0.0.1:1/chat"),
                                     modelID: "synthetic-model", authentication: .none)
        let session = mockSession(); defer { session.invalidateAndCancel() }
        let analyzer = CullingAutoAnalyzer(endpoint: endpoint, apiKey: "", session: session)
        var stale = try previous(); stale.sourceFingerprint = "old-source"
        do {
            _ = try await analyzer.reviewPhotoDetails(asset: asset(), url: URL(fileURLWithPath: "/does-not-exist"), purpose: "", previous: stale)
            XCTFail("Stale report must fail")
        } catch { XCTAssertEqual(error as? CullingStoreError, .sourceChanged("photo")) }
        var missing = try previous(); missing.analysis?.dimensionScores = nil
        for (source, previous) in [(asset(), missing), (asset(kind: .video), try previous())] {
            do {
                _ = try await analyzer.reviewPhotoDetails(asset: source, url: URL(fileURLWithPath: "/does-not-exist"), purpose: "", previous: previous)
                XCTFail("Incompatible baseline must fail")
            } catch let error as CullingAutoAnalysisError {
                guard case .insufficientEvidence = error else { return XCTFail("Wrong error") }
            }
        }
    }

    private func parse(_ object: [String: Any], previous: CullingSuggestion,
                       evidence: CullingAutoAnalyzer.Evidence? = nil) throws -> CullingSuggestion {
        let text = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        return try CullingAutoAnalyzer.parseDetailReview(text, asset: asset(), previous: previous,
            evidence: evidence ?? self.evidence(), modelID: "synthetic-model")
    }

    private func assertInconclusive(_ result: CullingSuggestion, comparedWith original: CullingSuggestion,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(result.analysis?.dimensionScores, original.analysis?.dimensionScores, file: file, line: line)
        XCTAssertEqual(result.analysis?.score, original.analysis?.score, file: file, line: line)
        XCTAssertEqual(result.grade, original.grade, file: file, line: line)
        XCTAssertEqual(result.analysis?.photoCalibration, original.analysis?.photoCalibration, file: file, line: line)
        XCTAssertTrue(result.analysis?.issues.contains { $0.code == "detail_review_inconclusive" } == true, file: file, line: line)
        XCTAssertFalse(result.analysis?.issues.contains { $0.code == "detail_review_pending" } == true, file: file, line: line)
        XCTAssertEqual(result.analysis?.reviewRecommended, true, file: file, line: line)
    }

    private func previous() throws -> CullingSuggestion {
        let dimensions: [Double] = [3, 4, 3.5, 4, 4]
        let calibration = CullingPhotoCalibration(visionScore: 0.65)
        let overall = try CullingScoring.overallScore(from: calibration)
        let score = try CullingScoring.score(for: dimensions, overallScore: overall)
        return CullingSuggestion(sourceFingerprint: "source-v1", grade: try CullingScoring.grade(for: score),
            reason: "整体观察保留：人物姿态自然，但疑似人物面部失焦。", method: "已有模型",
            analysis: CullingAutoReport(score: score, confidence: 0.7,
                issues: [
                    CullingIssue(code: "detail_review_pending", title: "技术疑点待原尺寸复核",
                        detail: "需要核对原始像素。", severity: "warning", confidence: 0.6),
                    CullingIssue(code: "editorial_limitation", title: "成片限制",
                        detail: "疑似人物面部失焦，需核对眼眶边缘。", severity: "info", confidence: 0.7, region: [0.2, 0.2, 0.2, 0.2]),
                    CullingIssue(code: "editorial_limitation", title: "成片限制",
                        detail: "背景线条分散注意力。", severity: "info", confidence: 0.7)
                ], strengths: ["人物姿态自然", "环境关系明确"], ranges: [], reviewRecommended: true,
                coverage: "已有整体观察范围", engineVersion: CullingAutoAnalyzer.engineVersion,
                perceptualHash: 17, luminanceVariance: 0.12, dimensionScores: dimensions,
                assessmentMode: "overview", photoCalibration: calibration, overallScore: overall, scoringVersion: CullingScoring.version))
    }

    private func learnedPrevious() throws -> CullingSuggestion {
        var original = try previous()
        original.analysis?.dimensionScores = [3, 3.5, 4]
        original.analysis?.scoringVersion = CullingScoring.photoVersion
        original.analysis?.score = 3.53
        original.grade = 4
        return try CullingAutoAnalyzer.applyingLearnedAesthetic(original,
            learned: .init(modelVersion: CullingLearnedScoring.modelVersion, predictedMean: 0.7))
    }

    private func reply(confirmed: Bool = true, technical: Int? = 6, confidence: Double = 0.94,
                       reason: String = "原尺寸眼眶边缘与睫毛纹理可辨。", checks: [[String: Any]]? = nil) -> [String: Any] {
        ["confirmed": confirmed, "technical": technical.map { $0 as Any } ?? NSNull(), "confidence": confidence,
         "reason": reason, "checks": checks ?? [check()]]
    }

    private func check(subject: String = "人物面部与左眼", region: [Double] = [0.2, 0.2, 0.2, 0.2],
                       kind: String = "focus", result: String = "clear", confidence: Double = 0.94,
                       resolves: [Int] = [1]) -> [String: Any] {
        ["image": 1, "subject": subject, "region": region, "kind": kind, "result": result,
         "confidence": confidence, "detail": result == "defect" ? "眼眶与睫毛边缘融合，缺少可辨细节。" : "眼眶轮廓单一，睫毛纹理可辨。", "resolves": resolves]
    }

    private func asset(kind: MediaKind = .image) -> MediaAssetRecord {
        MediaAssetRecord(id: "photo", rootID: "synthetic", relativePath: "photo.jpg", standardizedPath: "/synthetic/photo.jpg",
            fileSize: 4, modificationDate: Date(timeIntervalSince1970: 1), durationMS: 0, videoTrackCount: 0,
            audioTrackCount: 0, isPlayable: true, fingerprint: "source-v1", status: .ready, errorMessage: nil,
            firstSeenAt: Date(timeIntervalSince1970: 1), lastSeenAt: Date(timeIntervalSince1970: 1), mediaKind: kind)
    }

    private func evidence(native: Bool = true, nativeImage: Bool = true) -> CullingAutoAnalyzer.Evidence {
        let metrics = CullingImageMetrics(measuredWidth: 512, measuredHeight: 512, meanLuminance: 0.5,
            shadowFraction: 0.1, highlightFraction: 0.1, laplacianVariance: 30, edgeDensity: 0.2)
        return CullingAutoAnalyzer.Evidence(images: [
            .init(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), label: "合成整体图", timeMS: nil,
                  region: nil, sourcePixelDetail: false, metrics: metrics),
            .init(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), label: "合成面部裁块", timeMS: nil,
                  region: [0.1, 0.1, 0.5, 0.5], sourcePixelDetail: nativeImage, metrics: metrics)
        ], facts: "合成证据", coverage: "合成原尺寸裁块", nativeDetails: native,
            perceptualHash: 999, luminanceVariance: 0.9, aestheticScore: -0.8)
    }

    private func resolved(path: String, authentication: ModelAuthentication = .none) throws -> CullingAutoAnalyzer.ResolvedEndpoint {
        try CullingAutoAnalyzer.resolveEndpoint(ModelEndpoint(transport: .openAIChatCompletion,
            endpointURL: URL(string: "http://127.0.0.1:1/\(path)"), modelID: "synthetic-model", authentication: authentication),
            apiKey: authentication == .bearer ? "test-key" : "")
    }

    private func mockSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [DetailReviewProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class DetailReviewProtocol: URLProtocol, @unchecked Sendable {
    static let requests = DetailReviewRequestLog()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.path
        Self.requests.record(path)
        let denied = path.hasPrefix("/denied/")
        let text: String
        if path.hasPrefix("/outside-crop/") {
            // The available native crop is [0.1, 0.1, 0.5, 0.5]. This otherwise
            // valid response claims a defect in pixels that were never supplied.
            text = #"{"confirmed":true,"technical":0,"confidence":0.99,"reason":"模型声称主体细节受损。","checks":[{"image":1,"subject":"人物面部与左眼","region":[0.8,0.8,0.1,0.1],"kind":"focus","result":"defect","confidence":0.99,"detail":"模型声称眼部纹理不可辨。","resolves":[1]}]}"#
        } else {
            text = #"{"confirmed":true,"technical":6,"confidence":0.94,"reason":"原尺寸眼眶边缘与睫毛纹理可辨。","checks":[{"image":1,"subject":"人物面部与左眼","region":[0.2,0.2,0.2,0.2],"kind":"focus","result":"clear","confidence":0.94,"detail":"眼眶轮廓单一，睫毛纹理可辨。","resolves":[1]}]}"#
        }
        let payload: [String: Any] = denied ? ["error": "mock-secret"]
            : ["choices": [["message": ["content": text], "finish_reason": "stop"]]]
        let response = HTTPURLResponse(url: request.url!, statusCode: denied ? 401 : 200, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: payload))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class DetailReviewRequestLog: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    func record(_ path: String) { lock.withLock { paths.append(path) } }
    func count(for path: String) -> Int { lock.withLock { paths.filter { $0 == path }.count } }
}
