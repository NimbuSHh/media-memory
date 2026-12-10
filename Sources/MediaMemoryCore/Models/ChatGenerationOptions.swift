import Foundation

/// Optional generation parameters rejected by a chat service.
struct ChatGenerationOptions: OptionSet {
    let rawValue: Int
    static let template = Self(rawValue: 1 << 0)
    static let temperature = Self(rawValue: 1 << 1)
    static let legacyTokenLimit = Self(rawValue: 1 << 2)
    static let schema = Self(rawValue: 1 << 3)

    func payload(modelID: String, systemPrompt: String, content: [[String: Any]], tokenLimit: Int) -> [String: Any] {
        var payload: [String: Any] = [
            "model": modelID,
            "messages": [["role": "system", "content": systemPrompt], ["role": "user", "content": content]],
            (contains(.legacyTokenLimit) ? "max_completion_tokens" : "max_tokens"): tokenLimit
        ]
        if !contains(.temperature) { payload["temperature"] = 0 }
        if !contains(.template) { payload["chat_template_kwargs"] = ["enable_thinking": false] }
        return payload
    }

    /// Adapt an already-built selection request only after an explicit rejection.
    /// Each change removes the rejected key, so retries are naturally bounded.
    static func retryBody(status: Int, response: Data, request: URLRequest) throws -> Data? {
        guard [400, 422, 501].contains(status), let data = request.httpBody,
              var payload = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let option = rejection(status: status, body: String(decoding: response.prefix(1_000), as: UTF8.self),
                                     payload: payload) else { return nil }
        switch option {
        case .template: payload.removeValue(forKey: "chat_template_kwargs")
        case .temperature: payload.removeValue(forKey: "temperature")
        case .legacyTokenLimit: payload["max_completion_tokens"] = payload.removeValue(forKey: "max_tokens")
        default: return nil
        }
        return try JSONSerialization.data(withJSONObject: payload)
    }

    // Only negotiate parameters actually sent and explicitly rejected. Each
    // option disappears from subsequent requests for this endpoint and model.
    static func rejection(status: Int, body: String, payload: [String: Any]) -> Self? {
        guard [400, 422, 501].contains(status) else { return nil }
        let message = body.lowercased()
        let unsupported = ["unsupported", "not supported", "does not support", "unknown",
                           "unrecognized", "unexpected", "not permitted", "not allowed",
                           "extra_forbidden", "only the default", "not implemented"]
        guard unsupported.contains(where: message.contains) else { return nil }
        for (key, option) in [("chat_template_kwargs", Self.template), ("temperature", .temperature),
                              ("max_tokens", .legacyTokenLimit), ("response_format", .schema)]
            where payload[key] != nil && message.contains(key) {
            return option
        }
        if payload["response_format"] != nil && message.contains("json_schema") { return .schema }
        return nil
    }
}
