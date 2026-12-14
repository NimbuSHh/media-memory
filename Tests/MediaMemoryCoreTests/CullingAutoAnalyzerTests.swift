import Foundation
@testable import MediaMemoryCore
import XCTest

final class CullingAutoAnalyzerTests: XCTestCase, @unchecked Sendable {
    func testOnlyLoopbackEndpointsAreAcceptedAndLocalhostIsPinned() throws {
        for address in ["https://example.com/v1/chat/completions", "http://192.168.1.2/chat", "file:///tmp/model", "http://127.evil.example/chat", "http://user:pass@127.0.0.1/chat"] {
            XCTAssertThrowsError(try CullingAutoAnalyzer.resolveEndpoint(endpoint(address), apiKey: "secret"))
        }
        let local = try CullingAutoAnalyzer.resolveEndpoint(endpoint("http://localhost:8000/v1/chat/completions"), apiKey: "")
        XCTAssertEqual(local.url.host, "127.0.0.1")
        XCTAssertNoThrow(try CullingAutoAnalyzer.resolveEndpoint(endpoint("http://[::1]:8000/chat"), apiKey: ""))
        XCTAssertThrowsError(try CullingAutoAnalyzer.resolveEndpoint(endpoint("http://127.0.0.1/chat", authentication: .bearer), apiKey: ""))
    }

    func testMissingConfigurationFailsBeforeAttemptingToReadSource() async throws {
        let analyzer = CullingAutoAnalyzer(endpoint: nil, apiKey: "")
        do {
            _ = try await analyzer.analyze(asset: asset(), url: URL(fileURLWithPath: "/does-not-exist"), purpose: "选片")
            XCTFail("Missing configuration must not manufacture a three-star result")
        } catch let error as CullingAutoAnalysisError {
            XCTAssertTrue(error.isServiceFailure)
            guard case .missingEndpoint = error else { return XCTFail("Wrong error") }
        }
    }

    func testRequestUsesEvidenceWithoutRawMetricNamesAndHonorsNoAuthentication() throws {
        let resolved = try CullingAutoAnalyzer.resolveEndpoint(endpoint("http://127.0.0.1:8000/chat"), apiKey: "stale-secret")
        let request = try CullingAutoAnalyzer.makeRequest(endpoint: resolved, apiKey: "stale-secret", asset: asset(),
            purpose: "街头照片", evidence: evidence())
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        let body = try XCTUnwrap(request.httpBody)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
        XCTAssertNil(payload["response_format"])
        XCTAssertEqual((payload["chat_template_kwargs"] as? [String: Bool])?["enable_thinking"], false)
        let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
        let instructions = content.compactMap { $0["text"] as? String }.joined()
        XCTAssertFalse(instructions.contains("laplacianVariance"))
        XCTAssertFalse(instructions.contains("shadowFraction"))
        XCTAssertFalse(instructions.contains("edgeDensity"))
        XCTAssertFalse(String(decoding: body, as: UTF8.self).contains("stale-secret"))
        let imagePart = try XCTUnwrap(content.first { $0["type"] as? String == "image_url" })
        XCTAssertTrue((imagePart["image_url"] as? [String: String])?["url"]?.hasPrefix("data:image/jpeg;base64,") == true)
        let bearer = try CullingAutoAnalyzer.resolveEndpoint(endpoint("http://127.0.0.1/chat", authentication: .bearer), apiKey: "test-key")
        let authenticated = try CullingAutoAnalyzer.makeRequest(endpoint: bearer, apiKey: "test-key", asset: asset(), purpose: "", evidence: evidence())
        XCTAssertEqual(authenticated.value(forHTTPHeaderField: "Authorization"), "Bearer test-key")
    }

    func testPhotoOverviewAndDetailShareScaleWithoutChangingVideoRubric() throws {
        let resolved = try CullingAutoAnalyzer.resolveEndpoint(endpoint("http://127.0.0.1:8000/chat"), apiKey: "")
        func instructions(kind: MediaKind) throws -> (system: String, user: String) {
            let request = try CullingAutoAnalyzer.makeRequest(endpoint: resolved, apiKey: "",
                asset: asset(kind: kind), purpose: "", evidence: evidence())
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any])
            let messages = try XCTUnwrap(payload["messages"] as? [[String: Any]])
            let content = try XCTUnwrap(messages.last?["content"] as? [[String: Any]])
            return (try XCTUnwrap(messages.first?["content"] as? String), content.compactMap { $0["text"] as? String }.joined())
        }
        let photo = try instructions(kind: .image)
        XCTAssertTrue(CullingAutoAnalyzer.photoBatchRubric.contains(CullingPhotoRubric.assessment))
        XCTAssertTrue(photo.system.contains(CullingPhotoRubric.assessment))
        XCTAssertTrue(photo.user.contains("细节裁块仅用于核对主体技术问题"))
        XCTAssertFalse(photo.user.contains("\"grade\":3"), "A schema example must not anchor ratings to three stars")
        let video = try instructions(kind: .video)
        XCTAssertFalse(video.system.contains(CullingPhotoRubric.assessment))
        XCTAssertTrue(video.user.contains("不能假装观察到未覆盖的运动"))
        XCTAssertTrue(video.user.contains("视频ranges"))
        XCTAssertTrue(video.user.contains("\"grade\":3"), "Video's existing request contract remains unchanged")
    }

    func testPhotoReplyBindsSourceAndParsesWrappedJSONWithBracesInsideStrings() throws {
        let json = try reply(grade: 4, score: 82, reason: "衣领边缘可辨，招牌中的 {文字} 只是被摄内容。")
        let result = try CullingAutoAnalyzer.parse("```json\n\(json)\n```", asset: asset(), evidence: evidence(), modelID: "test")
        XCTAssertEqual(result.grade, 4)
        XCTAssertEqual(result.sourceFingerprint, "source-fingerprint")
        XCTAssertEqual(result.analysis?.score, 82)
        XCTAssertEqual(result.analysis?.engineVersion, CullingAutoAnalyzer.engineVersion)
        XCTAssertEqual(result.analysis?.perceptualHash, 17)
        XCTAssertTrue(result.reason.contains("{文字}"))
    }

    func testInvalidModelOutputNeverBecomesADefaultRating() throws {
        for text in ["not JSON", "{\"grade\":3}", try reply(grade: 0), try reply(score: 101), try reply(confidence: 1.2),
                     try reply(grade: 5, strengths: ["一个优点"]),
                     try reply(issues: [issue(region: [0.8, 0.2, 0.3, 0.2])])] {
            XCTAssertThrowsError(try CullingAutoAnalyzer.parse(text, asset: asset(), evidence: evidence(), modelID: "test"))
        }
    }

    func testNativeSevereFocusCanProduceRejectCandidateButPreviewAndBokehCannot() throws {
        let severe = issue(code: "severe_subject_focus", title: "主体严重失焦", severity: "severe", confidence: 0.96)
        let text = try reply(grade: -1, score: 8, confidence: 0.96, issues: [severe])
        let result = try CullingAutoAnalyzer.parse(text, asset: asset(), evidence: evidence(), modelID: "test")
        XCTAssertEqual(result.grade, -1)
        XCTAssertEqual(result.analysis?.issues.first?.confidence, 0.96)
        XCTAssertTrue(result.analysis?.issues.first?.title.contains("疑似") == true)
        XCTAssertEqual(result.analysis?.reviewRecommended, true)
        XCTAssertThrowsError(try CullingAutoAnalyzer.parse(text, asset: asset(), evidence: evidence(native: false), modelID: "test"))
        let background = try reply(grade: -1, score: 5, confidence: 0.99,
            issues: [issue(code: "background_blur", severity: "severe", confidence: 0.99)])
        XCTAssertThrowsError(try CullingAutoAnalyzer.parse(background, asset: asset(), evidence: evidence(), modelID: "test"))
    }

    func testEyesRemainUncertainAndMissingNativeDetailRequiresReview() throws {
        let text = try reply(grade: 3, confidence: 0.99,
            issues: [issue(code: "closed_eyes", title: "闭眼", severity: "severe", confidence: 0.99)])
        let result = try CullingAutoAnalyzer.parse(text, asset: asset(), evidence: evidence(native: false), modelID: "test")
        XCTAssertEqual(result.grade, 3)
        XCTAssertEqual(result.analysis?.confidence, 0.65)
        XCTAssertEqual(result.analysis?.issues.first?.confidence, 0.6)
        XCTAssertEqual(result.analysis?.issues.first?.severity, "warning")
        XCTAssertTrue(result.analysis?.issues.first?.title.contains("疑似") == true)
        XCTAssertTrue(result.analysis?.issues.contains { $0.code == "native_detail_unavailable" } == true)
        XCTAssertEqual(result.analysis?.reviewRecommended, true)
    }

    func testVideoReportsActualSampleEvidenceAndNeverClaimsAudioAssessment() throws {
        let ranges: [[String: Any]] = [["startMS": 0, "endMS": 600, "use": "visual", "evidenceTimesMS": [0, 600]]]
        let text = try reply(grade: 4, score: 80, confidence: 0.95,
            issues: [issue(code: "obstruction", timeMS: 600)], ranges: ranges)
        let result = try CullingAutoAnalyzer.parse(text, asset: asset(kind: .video), evidence: evidence(video: true), modelID: "test")
        XCTAssertEqual(result.grade, 4)
        XCTAssertEqual(result.analysis?.confidence, 0.75)
        XCTAssertEqual(result.analysis?.ranges.first?.use, .visual)
        XCTAssertEqual(result.analysis?.ranges.first?.sourceFingerprint, "source-fingerprint")
        XCTAssertEqual(result.analysis?.reviewRecommended, true)
        XCTAssertTrue(result.analysis?.issues.contains { $0.code == "audio_not_evaluated" } == true)
        XCTAssertTrue(result.analysis?.issues.contains { $0.code == "sparse_video_coverage" } == true)
        let invalidReplies = [
            try reply(grade: -1, score: 5, confidence: 0.99),
            try reply(issues: [issue(timeMS: 2_000)]),
            try reply(issues: [issue(code: "audio_distortion", title: "声音失真", timeMS: 600)]),
            try reply(ranges: [["startMS": 0, "endMS": 600, "use": "audio", "evidenceTimesMS": [0, 600]]]),
            try reply(ranges: [["startMS": 0, "endMS": 3_600, "use": "visual", "evidenceTimesMS": [0, 3_600]]])
        ]
        for invalid in invalidReplies {
            XCTAssertThrowsError(try CullingAutoAnalyzer.parse(invalid, asset: asset(kind: .video), evidence: evidence(video: true), modelID: "test"))
        }
    }

    func testVideoSamplingIsBoundedAndDistributedAcrossTheTimeline() {
        for duration: Int64 in [1, 350, 1_500, 10_000, 120_000, 3_600_000] {
            let times = CullingAutoAnalyzer.sampleTimes(durationMS: duration)
            XCTAssertLessThanOrEqual(times.count, 8)
            XCTAssertEqual(times.first, 0)
            XCTAssertEqual(times.last, duration - 1)
            XCTAssertEqual(times, times.sorted())
            XCTAssertEqual(Set(times).count, times.count)
            XCTAssertTrue(times.allSatisfy { $0 >= 0 && $0 < duration })
        }
    }

    func testTransportStatusErrorsDoNotExposeCredentialsOrServerBody() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let success = try await CullingAutoAnalyzer.completion(request: request("ok"), requestedModelID: "alias", session: session)
        XCTAssertEqual(success.model.displayName, "served-vision")
        XCTAssertEqual(success.text, "{\"grade\":4}")
        for path in ["unauthorized", "unreachable", "server-error"] {
            do {
                _ = try await CullingAutoAnalyzer.completion(request: request(path), requestedModelID: "alias", session: session)
                XCTFail("Expected service failure")
            } catch let error as CullingAutoAnalysisError {
                XCTAssertTrue(error.isServiceFailure)
                XCTAssertFalse(error.localizedDescription.contains("do-not-leak"))
            }
        }
        do {
            _ = try await CullingAutoAnalyzer.completion(request: request("truncated"), requestedModelID: "alias", session: session)
            XCTFail("Truncated response cannot become a rating")
        } catch let error as CullingAutoAnalysisError { XCTAssertFalse(error.isServiceFailure) }
    }

    func testSelectionRetriesOnlyRejectedGenerationOptionsAndKeepsTheRequestModel() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        var call = request("strict")
        call.httpMethod = "POST"
        call.httpBody = try JSONSerialization.data(withJSONObject: [
            "model": "alias", "messages": ["test"], "max_tokens": 100, "temperature": 0,
            "chat_template_kwargs": ["enable_thinking": false]
        ])
        let result = try await CullingAutoAnalyzer.completion(request: call, requestedModelID: "alias", session: session)
        XCTAssertEqual(result.model.requestedID, "alias")
        XCTAssertEqual(result.model.reportedID, "served-vision")
    }

    func testTransportCancellationPropagatesWithoutFallback() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let request = request("pending")
        let task = Task { try await CullingAutoAnalyzer.completion(request: request, requestedModelID: "alias", session: session) }
        try await Task.sleep(for: .milliseconds(10))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled request must not return a rating") }
        catch { XCTAssertTrue(error is CancellationError) }
    }

    func testRawCalibrationWithoutUploadCallbackFallsBackAndCancellationDrainsTheChild() async throws {
        let session = makeSession()
        defer { session.invalidateAndCancel() }
        let input = CullingAnalysisInput(asset: asset(), url: URL(fileURLWithPath: "/synthetic.jpg"))
        let photos = [CullingAutoAnalyzer.BatchEvidence(input: input, jpeg: Data(), hash: nil,
            variance: nil, coverage: "", isRaw: true)]
        let (completion, predictions) = try await CullingAutoAnalyzer.calibratedCompletion(request: request("ok"),
            modelID: "alias", session: session, evidence: photos, inspector: .shared, overlap: true)
        XCTAssertEqual(completion.text, "{\"grade\":4}")
        XCTAssertTrue(predictions.values.isEmpty)
        let pending = request("pending")
        let task = Task {
            try await CullingAutoAnalyzer.calibratedCompletion(request: pending, modelID: "alias", session: session,
                evidence: photos, inspector: .shared, overlap: true)
        }
        try await Task.sleep(for: .milliseconds(10))
        task.cancel()
        do { _ = try await task.value; XCTFail("Cancelled request returned a prediction") }
        catch is CancellationError { }
        do {
            _ = try await CullingAutoAnalyzer.calibratedCompletion(request: request("unauthorized"),
                modelID: "alias", session: session, evidence: photos, inspector: .shared, overlap: true)
            XCTFail("A rejected request cannot become a rating")
        } catch CullingAutoAnalysisError.unauthorized { }
    }

    func testRedirectPolicyNeverForwardsImageBodyOrBearer() {
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let original = request("ok")
        let task = session.dataTask(with: original)
        let response = HTTPURLResponse(url: original.url!, statusCode: 307, httpVersion: "HTTP/1.1", headerFields: nil)!
        let result = RedirectResult()
        CullingNoRedirectDelegate().urlSession(session, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://external.example/upload")!)) { request in
                result.record(request)
            }
        XCTAssertTrue(result.called)
        XCTAssertNil(result.request)
    }

    private func endpoint(_ address: String, authentication: ModelAuthentication = .none) -> ModelEndpoint {
        ModelEndpoint(transport: .openAIChatCompletion, endpointURL: URL(string: address), modelID: "synthetic-model", authentication: authentication)
    }

    private func asset(kind: MediaKind = .image) -> MediaAssetRecord {
        MediaAssetRecord(id: "asset", rootID: "root", relativePath: "synthetic.jpg", standardizedPath: "/synthetic.jpg",
            fileSize: 100, modificationDate: Date(timeIntervalSince1970: 0), durationMS: kind == .video ? 10_000 : 1_000,
            videoTrackCount: kind == .video ? 1 : 0, audioTrackCount: kind == .video ? 1 : 0, isPlayable: true,
            fingerprint: "source-fingerprint", status: .ready, errorMessage: nil,
            firstSeenAt: Date(), lastSeenAt: Date(), mediaKind: kind)
    }

    private func evidence(native: Bool = true, video: Bool = false) -> CullingAutoAnalyzer.Evidence {
        let metrics = CullingImageMetrics(measuredWidth: 512, measuredHeight: 384, meanLuminance: 0.5,
            shadowFraction: 0.1, highlightFraction: 0.1, laplacianVariance: 102, edgeDensity: 0.2)
        let times: [Int64?] = video ? [0, 600, 3_000, 3_600, 6_000, 6_600, 9_399, 9_999] : [nil]
        let images = times.map { CullingAutoAnalyzer.EvidenceImage(jpeg: Data([0xff, 0xd8, 0xff, 0xd9]), label: "合成证据",
            timeMS: $0, region: nil, sourcePixelDetail: native && !video, metrics: metrics) }
        return CullingAutoAnalyzer.Evidence(images: images, facts: "合成测试证据", coverage: video ? "抽帧，音频未评估" : "完整像素与整体图",
            nativeDetails: native && !video, perceptualHash: video ? nil : 17, luminanceVariance: video ? nil : 100)
    }

    private func issue(code: String = "possible_soft_subject", title: String = "主体偏软", severity: String = "warning",
                       confidence: Double = 0.7, timeMS: Int64? = nil, region: [Double]? = nil) -> [String: Any] {
        ["code": code, "title": title, "detail": "主体衣物边缘缺少可辨细节，需要核对。", "severity": severity,
         "confidence": confidence, "timeMS": timeMS.map { $0 as Any } ?? NSNull(), "region": region.map { $0 as Any } ?? NSNull()]
    }

    private func reply(grade: Int = 3, score: Int = 65, confidence: Double = 0.9,
                       reason: String = "主体轮廓可辨，画面层次清楚，边缘干扰使优先级有限。",
                       issues: [[String: Any]] = [], strengths: [String] = ["主体轮廓与背景有区分", "人物衣物边缘可辨"],
                       ranges: [[String: Any]] = []) throws -> String {
        let object: [String: Any] = ["grade": grade, "score": score, "confidence": confidence,
            "reason": reason, "issues": issues, "strengths": strengths, "ranges": ranges, "reviewRecommended": false]
        return String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }

    private func request(_ path: String) -> URLRequest { URLRequest(url: URL(string: "http://127.0.0.1/\(path)")!) }
    private func makeSession() -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [CullingModelURLProtocol.self]
        return URLSession(configuration: configuration)
    }
}

private final class CullingModelURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let path = request.url!.lastPathComponent
        if path == "pending" { return }
        if path == "unreachable" { client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost)); return }
        var status = path == "unauthorized" ? 401 : path == "server-error" ? 500 : 200
        var payload: [String: Any] = status == 200
            ? ["model": "served-vision", "choices": [["message": ["content": "{\"grade\":4}"], "finish_reason": path == "truncated" ? "length" : "stop"]]]
            : ["error": "Bearer do-not-leak"]
        if path == "strict" {
            let body = ModelURLProtocol.decodeBody(request)
            if let key = ["chat_template_kwargs", "temperature", "max_tokens"].first(where: { body?[$0] != nil }) {
                status = 422
                payload = ["error": "unsupported parameter " + key]
            } else if body?["model"] as? String != "alias" || body?["max_completion_tokens"] as? Int != 100
                        || body?["messages"] as? [String] != ["test"] {
                status = 400
                payload = ["error": "request lost required fields"]
            }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: payload))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class RedirectResult: @unchecked Sendable {
    private let lock = NSLock()
    private var state: (Bool, URLRequest?) = (false, nil)
    var called: Bool { lock.withLock { state.0 } }
    var request: URLRequest? { lock.withLock { state.1 } }
    func record(_ value: URLRequest?) { lock.withLock { state = (true, value) } }
}
