import Foundation

/// Only the service envelope can supply model attribution.
enum VisualDescriptionOutput {
    static var format: [String: Any] {
        let strings: [String: Any] = ["type": "array", "items": ["type": "string"]]
        let schema: [String: Any] = [
            "type": "object",
            "properties": [
                "summary": ["type": "string"],
                "visible_details": strings,
                "uncertainty": strings
            ],
            "required": ["summary", "visible_details", "uncertainty"],
            "additionalProperties": false
        ]
        return ["type": "json_schema", "json_schema": [
            "name": "visual_description", "strict": true, "schema": schema
        ]]
    }

    static func readCompletion(_ data: Data, requestedModelID: String) throws -> SegmentDescription {
        guard let response = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = response["choices"] as? [[String: Any]], let choice = choices.first,
              let message = choice["message"] as? [String: Any] else {
            throw ModelServiceError.invalidResponse
        }
        let parts = message["content"] as? [[String: Any]]
        if choice["finish_reason"] as? String == "content_filter"
            || !(message["refusal"] as? String ?? "").isEmpty
            || parts?.contains(where: { $0["type"] as? String == "refusal" }) == true {
            throw ModelServiceError.descriptionDeclined
        }
        if choice["finish_reason"] as? String == "length" {
            throw ModelServiceError.invalidModelOutput("输出达到长度上限，画面描述可能不完整")
        }
        let text = message["content"] as? String ?? parts?.compactMap { part in
            part["type"] as? String == "text" ? part["text"] as? String : nil
        }.joined() ?? ""
        var description = try decode(text)
        description.generationModel = GenerationModel(requestedID: requestedModelID, reportedID: response["model"] as? String)
        return description
    }

    static func decode(_ text: String) throws -> SegmentDescription {
        var content = text.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        if content.hasPrefix("<think>") {
            guard let end = content.range(of: "</think>") else {
                throw ModelServiceError.invalidModelOutput("只收到了未完成的思考内容")
            }
            content = content[end.upperBound...]
        }
        // Keep the entire outer array/object. Extracting the first balanced
        // inner object would silently accept truncated wrappers or two answers.
        guard let start = content.firstIndex(where: { $0 == "{" || $0 == "[" }),
              let end = content.lastIndex(where: { $0 == "}" || $0 == "]" }), start <= end,
              !content[content.index(after: end)...].contains(where: { $0 == "{" || $0 == "[" }),
              var value = try? JSONSerialization.jsonObject(with: Data(content[start...end].utf8)) else {
            throw ModelServiceError.invalidModelOutput("回复中缺少一份完整的 JSON 画面描述")
        }
        // Unwrap only unambiguous containers, regardless of the model's wrapper name.
        for _ in 0..<8 {
            if let array = value as? [Any], array.count == 1 {
                value = array[0]
                continue
            }
            guard let object = value as? [String: Any] else { break }
            if let summary = object["summary"] as? String {
                let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let details = strings(object["visible_details"] ?? object["visibleDetails"]),
                      let uncertainty = strings(object["uncertainty"]) else { break }
                return SegmentDescription(summary: trimmed, visibleDetails: details, uncertainty: uncertainty)
            }
            guard object.count == 1, let nested = object.values.first else { break }
            value = nested
        }
        throw ModelServiceError.invalidModelOutput("需要一份有摘要、可见细节和不确定项的画面描述")
    }

    private static func strings(_ value: Any?) -> [String]? {
        if let string = value as? String {
            return string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? [] : [string]
        }
        return value as? [String]
    }
}
