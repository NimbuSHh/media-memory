import CryptoKit
import Foundation

public struct ModelTranscription: Decodable, Equatable, Sendable {
    public let text: String
    public let language: String?
    public let duration: Double?
}

/// 仅后台描述参与跨修订复用。仅完整、未协商降级的模型请求可以提供证明。
struct VerifiedDescription: Sendable {
    let value: SegmentDescription
    let requestDigest: String?
    let reusedRunID: String?
    var proof: String? = nil

    struct Candidate: Sendable {
        let runID: String
        let digest: String
        let value: SegmentDescription
        var proof: String? = nil
    }
}

public struct TimedImageInput: Equatable, Sendable {
    public let timeMS: Int64
    public let url: URL

    public init(timeMS: Int64, url: URL) {
        self.timeMS = timeMS
        self.url = url
    }
}

public enum ModelServiceError: Error, LocalizedError, Sendable {
    case invalidEndpoint
    case descriptionDeclined
    case invalidResponse
    case invalidModelOutput(String)
    case httpStatus(Int, String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpoint:
            "模型服务请求地址无效。"
        case .descriptionDeclined:
            "模型服务拒绝生成此画面的描述。"
        case .invalidResponse:
            "模型服务返回了无效响应。"
        case let .invalidModelOutput(message):
            "模型返回内容不符合接口契约：\(message)"
        case let .httpStatus(status, message):
            "模型服务请求失败（HTTP \(status)）：\(message)"
        }
    }
}

/// HTTP adapters are capability-specific and provider-neutral. Endpoint URLs
/// are complete request URLs, so a local and a remote implementation are
/// interchangeable when they implement the same request/response contract.
public actor HTTPModelClient {
    private let session: URLSession
    private var descriptionOptions: [DescriptionEndpoint: ChatGenerationOptions] = [:]

    // The endpoint and proof must come from the same response. Concurrent
    // requests can complete out of order, including a model alias mismatch.
    private var lastLocalOMLX: (endpoint: DescriptionEndpoint, proof: DescriptionProof?)?

    func observedLocalOMLX(url: URL, model: String) -> Bool {
        lastLocalOMLX?.endpoint == DescriptionEndpoint(url: url, model: model)
    }

    public init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = 300
            configuration.timeoutIntervalForResource = 600
            self.session = URLSession(configuration: configuration)
        }
    }

    public func transcribe(
        endpointURL: URL,
        apiKey: String,
        audioURL: URL,
        modelID: String,
        language: String? = nil
    ) async throws -> ModelTranscription {
        let boundary = "MediaMemory-\(UUID().uuidString)"
        var body = Data()
        appendField(name: "model", value: modelID, boundary: boundary, to: &body)
        if let language, !language.isEmpty {
            appendField(name: "language", value: language, boundary: boundary, to: &body)
        }
        let audio = try await Self.readFile(at: audioURL)
        appendFile(
            name: "file",
            filename: audioURL.lastPathComponent,
            mimeType: audioURL.pathExtension.lowercased() == "m4a" ? "audio/mp4" : "audio/wav",
            data: audio,
            boundary: boundary,
            to: &body
        )
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = try request(url: endpointURL, apiKey: apiKey)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data = try await responseData(for: request)
        return try JSONDecoder().decode(ModelTranscription.self, from: data)
    }

    /// Media Memory alignment HTTP contract: multipart fields `model`, `text`,
    /// `language`, and `file`; response `{ "items": [{text,start_ms,end_ms}] }`.
    public func align(
        endpointURL: URL,
        apiKey: String,
        audioURL: URL,
        text: String,
        language: String,
        modelID: String
    ) async throws -> [AlignedToken] {
        let boundary = "MediaMemory-\(UUID().uuidString)"
        var body = Data()
        appendField(name: "model", value: modelID, boundary: boundary, to: &body)
        appendField(name: "text", value: text, boundary: boundary, to: &body)
        appendField(name: "language", value: language, boundary: boundary, to: &body)
        appendFile(
            name: "file",
            filename: audioURL.lastPathComponent,
            mimeType: audioURL.pathExtension.lowercased() == "m4a" ? "audio/mp4" : "audio/wav",
            data: try await Self.readFile(at: audioURL),
            boundary: boundary,
            to: &body
        )
        body.append(Data("--\(boundary)--\r\n".utf8))

        var request = try request(url: endpointURL, apiKey: apiKey)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data = try await responseData(for: request)
        return try JSONDecoder().decode(AlignmentResponse.self, from: data).items
    }

    /// Media Memory multimodal embedding HTTP contract. Images are ordered data
    /// URLs; the service returns one vector plus optional dimension and norm.
    public func embed(
        endpointURL: URL,
        apiKey: String,
        text: String,
        imageURLs: [URL],
        instruction: String,
        modelID: String
    ) async throws -> EmbeddingVector {
        var images: [String] = []
        for imageURL in imageURLs {
            try Task.checkCancellation()
            let data = try await Self.readFile(at: imageURL)
            let mimeType = imageURL.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"
            images.append("data:\(mimeType);base64,\(data.base64EncodedString())")
        }
        let payload = EmbeddingRequest(
            model: modelID,
            input: .init(text: text, images: images, instruction: instruction)
        )
        var request = try request(url: endpointURL, apiKey: apiKey)
        request.timeoutInterval = 300
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(payload)
        let data = try await responseData(for: request)
        let result = try JSONDecoder().decode(EmbeddingResponse.self, from: data)
        let dimension = result.dimension ?? result.vector.count
        guard !result.vector.isEmpty,
              dimension == result.vector.count,
              result.vector.allSatisfy(\.isFinite) else {
            throw ModelServiceError.invalidModelOutput("向量为空、维度不匹配或包含非有限值")
        }
        let norm = result.norm ?? sqrt(result.vector.reduce(0) { $0 + Double($1 * $1) })
        guard norm.isFinite, norm > 0 else {
            throw ModelServiceError.invalidModelOutput("向量范数无效")
        }
        return EmbeddingVector(values: result.vector, norm: norm)
    }

    public func describeSegment(
        endpointURL: URL,
        apiKey: String,
        kind: MediaKind,
        images: [TimedImageInput],
        evidenceText: String,
        modelID: String
    ) async throws -> SegmentDescription {
        try await verifiedDescription(
            endpointURL: endpointURL, apiKey: apiKey, kind: kind, images: images,
            evidenceText: evidenceText, modelID: modelID, candidate: nil, verify: false
        ).value
    }

    func verifiedDescription(
        endpointURL: URL, apiKey: String, kind: MediaKind, images: [TimedImageInput],
        evidenceText: String, modelID: String, candidate: VerifiedDescription.Candidate?, verify: Bool,
        localProof: (@Sendable () -> DescriptionProof?)? = nil
    ) async throws -> VerifiedDescription {
        let systemPrompt: String
        let leadText: String
        let imageLabel: (Int64) -> String
        switch kind {
        case .video:
            systemPrompt = """
            你是视频片段的视觉描述器，只能依据给定关键帧与 ASR/OCR 证据
            描述可观察事实。不要猜测身份、关系、地点、意图、情绪或声音。
            """
            leadText = """
            以下图片按源视频时间顺序排列，是你唯一的视觉输入。
            你没有音频输入：禁止描述、推测或虚构任何声音、语音或音乐内容。
            ASR/OCR 证据如下（语音与画面文字以证据为准，描述中不要罗列文字清单）：
            \(evidenceText)
            只输出一个 JSON 对象，禁止输出 JSON 以外的任何文字或代码块标记。
            根对象直接包含 summary（字符串）、visible_details 和 uncertainty（字符串数组）。
            每个片段只写一份描述；没有条目时使用空数组 []。
            summary 组织片段整体叙述；visible_details 逐条描述可观察事实；
            无法确认的内容写入 uncertainty。
            """
            imageLabel = { String(format: "源视频时间 %.3f 秒：", Double($0) / 1_000) }
        case .image:
            systemPrompt = """
            你是图片的视觉描述器，只能依据给定图片与 OCR 证据描述可观察
            事实。不要猜测身份、关系、地点、意图、情绪或声音。
            """
            leadText = """
            以下图片是你唯一的视觉输入。
            你没有音频输入：禁止描述、推测或虚构任何声音、语音或音乐内容。
            OCR 证据如下（画面文字以证据为准，描述中不要罗列文字清单）：
            \(evidenceText)
            只输出一个 JSON 对象，禁止输出 JSON 以外的任何文字或代码块标记。
            根对象直接包含 summary（字符串）、visible_details 和 uncertainty（字符串数组）。
            每张图片只写一份描述；没有条目时使用空数组 []。
            summary 组织图片整体叙述；visible_details 逐条描述可观察事实；
            无法确认的内容写入 uncertainty。
            """
            imageLabel = { _ in "图片：" }
        }
        var content: [[String: Any]] = [[
            "type": "text",
            "text": leadText
        ]]
        for image in images {
            try Task.checkCancellation()
            let data = try await Self.readFile(at: image.url)
            let mimeType = image.url.pathExtension.lowercased() == "png" ? "image/png" : "image/jpeg"
            content.append([
                "type": "text",
                "text": imageLabel(image.timeMS)
            ])
            content.append([
                "type": "image_url",
                "image_url": ["url": "data:\(mimeType);base64,\(data.base64EncodedString())"]
            ])
        }

        let endpoint = DescriptionEndpoint(url: endpointURL, model: modelID)
        var request = try request(url: endpointURL, apiKey: apiKey)
        request.timeoutInterval = 600
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var repairing = false
        while true {
            try Task.checkCancellation()
            let rejected = descriptionOptions[endpoint] ?? []
            var instructions = systemPrompt
            if repairing {
                instructions += """

                重新根据原图与证据生成一份完整的描述。直接输出具有以下字段的 JSON：
                {"summary":"整体画面描述","visible_details":["可观察事实"],"uncertainty":[]}
                将示例文字替换为本次观察，只用一个对象，尽量简短。
                """
            }
            var payload = rejected.payload(modelID: modelID, systemPrompt: instructions, content: content,
                                           tokenLimit: repairing ? 1600 : 800)
            // Keep successful oMLX requests on the fast MTP path. Ask for
            // constrained decoding only after an actual malformed completion.
            if repairing && !rejected.contains(.schema) {
                payload["response_format"] = VisualDescriptionOutput.format
            }
            // 序列化一次。直接核对真实请求体，包含提示、所有时间标签、完整图像和生成参数。
            let scope = endpointURL.isLoopbackHost ? localProof?() : nil
            let canVerify = (verify || scope != nil) && !repairing && rejected.isEmpty
            let body = try JSONSerialization.data(withJSONObject: payload, options: canVerify ? [.sortedKeys] : [])
            let digest = canVerify ? Data(SHA256.hash(data: body)).base64EncodedString() : nil
            if let candidate, let digest, candidate.digest == digest,
               verify || (lastLocalOMLX?.endpoint == endpoint && lastLocalOMLX?.proof == scope &&
                          scope?.accepts(candidate) == true && scope == localProof?()) {
                try Task.checkCancellation()
                return VerifiedDescription(value: candidate.value, requestDigest: digest,
                                           reusedRunID: candidate.runID, proof: candidate.proof)
            }
            request.httpBody = body
            lastLocalOMLX?.proof = nil
            PipelineTiming.mark("description_http_attempt", id: "model")
            do {
                let (data, response) = try await checkedResponse(for: request)
                try Task.checkCancellation()
                let value = try VisualDescriptionOutput.readCompletion(data, requestedModelID: modelID)
                // Detect the actual serving process without probing a management
                // endpoint, guessing from a model name, or sending an extra request.
                let requestID = response.value(forHTTPHeaderField: "X-oMLX-Request-ID")
                let local = endpointURL.isLoopbackHost && response.url == endpointURL && requestID?.isEmpty == false
                lastLocalOMLX = local ? (endpoint, nil) : nil
                var result = VerifiedDescription(value: value, requestDigest: digest, reusedRunID: nil)
                if let scope, let digest, local, value.generationModel?.reportedID == modelID,
                   scope == localProof?() {
                    lastLocalOMLX?.proof = scope
                    result.proof = scope.seal(request: digest, value: value)
                }
                return result
            } catch let ModelServiceError.httpStatus(status, body) {
                guard let option = ChatGenerationOptions.rejection(status: status, body: body, payload: payload) else {
                    throw ModelServiceError.httpStatus(status, body)
                }
                descriptionOptions[endpoint, default: []].insert(option)
            } catch let ModelServiceError.invalidModelOutput(reason) {
                guard !repairing else {
                    throw ModelServiceError.invalidModelOutput("模型 \(modelID) 重新生成后仍未返回有效画面描述：\(reason)")
                }
                repairing = true
            }
        }
    }

    private func request(url: URL, apiKey: String) throws -> URLRequest {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), url.host != nil else {
            throw ModelServiceError.invalidEndpoint
        }
        var request = URLRequest(url: url)
        let trimmed = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            request.setValue("Bearer \(trimmed)", forHTTPHeaderField: "Authorization")
        }
        return request
    }

    private func responseData(for request: URLRequest) async throws -> Data {
        try await checkedResponse(for: request).0
    }

    private func checkedResponse(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ModelServiceError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            let message = String(data: data.prefix(1_000), encoding: .utf8) ?? "无响应正文"
            throw ModelServiceError.httpStatus(http.statusCode, message)
        }
        return (data, http)
    }

    private nonisolated static func readFile(at url: URL) async throws -> Data {
        let task = Task.detached(priority: .utility) {
            try Task.checkCancellation()
            return try Data(contentsOf: url, options: .mappedIfSafe)
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func appendField(
        name: String,
        value: String,
        boundary: String,
        to data: inout Data
    ) {
        data.append(Data("--\(boundary)\r\n".utf8))
        data.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
        data.append(Data("\(value)\r\n".utf8))
    }

    private func appendFile(
        name: String,
        filename: String,
        mimeType: String,
        data fileData: Data,
        boundary: String,
        to data: inout Data
    ) {
        data.append(Data("--\(boundary)\r\n".utf8))
        data.append(Data("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(filename)\"\r\n".utf8))
        data.append(Data("Content-Type: \(mimeType)\r\n\r\n".utf8))
        data.append(fileData)
        data.append(Data("\r\n".utf8))
    }
}

private struct AlignmentResponse: Decodable { let items: [AlignedToken] }

private struct DescriptionEndpoint: Hashable {
    let url: URL
    let model: String
}

private struct EmbeddingRequest: Encodable {
    struct Input: Encodable {
        let text: String
        let images: [String]
        let instruction: String
    }
    let model: String
    let input: Input
}

private struct EmbeddingResponse: Decodable {
    let dimension: Int?
    let vector: [Float]
    let norm: Double?
}
