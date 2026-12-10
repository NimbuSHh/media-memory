import Foundation

/// One model observation can supply both absolute photo assessments and relative
/// choices. The absolute scoring formula remains independent of those choices.
extension CullingAutoAnalyzer {
    nonisolated static let jointAssessmentInstructions = """
    只有请求列出的评分ID需要photoScores；已评分照片不得重打分。
    对这些照片逐张使用同一绝对标准，不按组内名次分配分数，不为拉开差距加减分；组内最好也可能整体不合适。
    \(CullingPhotoRubric.assessment)
    photoScores每项为{"id":"p1","p":"具体优点","n":"具体缺点","r":[6,6,6,6,6],"q":false}。
    r依次为T/C/L/M/E的0...10整数。p、n各不超过16汉字，无实际优缺点可留空。
    主体疑似失焦、微抖、意外闭眼或关键细节不足以判断时q=true，并在n写明部位和疑点。
    风格模糊、背景散景、浅景深、背影或熟睡本身不构成技术错误。q=false不代表已核实原尺寸细节。
    photoScores与比较字段是同一次观察的两种输出：不得用总分或星级替代比较理由。
    """

    /// Parse independently from the comparison fields. A malformed relationship
    /// must not discard valid per-photo observations, or vice versa.
    nonisolated static func parseJointScores(_ text: String, evidence: [BatchEvidence],
        aliases: [String: String], modelID: String) -> [CullingAnalysisResult] {
        guard !evidence.isEmpty else { return [] }
        do {
            guard let json = jsonObject(in: text), let data = json.data(using: .utf8),
                  let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = root["photoScores"] as? [Any], rows.count <= 12 else {
                throw CullingAutoAnalysisError.invalidModelOutput("联合评审缺少逐张评分。")
            }
            let indices = Dictionary(uniqueKeysWithValues: evidence.enumerated().compactMap { index, photo in
                aliases[photo.input.asset.id].map { ($0, index) }
            })
            let mapped = rows.compactMap { row -> [String: Any]? in
                guard var row = row as? [String: Any], let alias = row["id"] as? String,
                      let index = indices[alias] else { return nil }
                row["i"] = index
                return row
            }
            let body = try JSONSerialization.data(withJSONObject: ["items": mapped])
            return try parsePhotoBatch(String(decoding: body, as: UTF8.self), evidence: evidence, modelID: modelID).map { result in
                var suggestion = result.suggestion
                suggestion?.analysis?.engineVersion = jointEngineVersion
                suggestion?.method = "本机视觉模型 \(modelID) · 组内联合评审"
                return .init(assetID: result.assetID, suggestion: suggestion, failure: result.failure)
            }
        } catch {
            return evidence.map { .init(assetID: $0.input.asset.id, suggestion: nil, failure: error.localizedDescription) }
        }
    }

    nonisolated static func parseJointTechnicalReview(_ text: String, alias: String,
        asset: MediaAssetRecord, previous: CullingSuggestion, evidence: Evidence,
        modelID: String) throws -> CullingSuggestion {
        guard let json = jsonObject(in: text), let data = json.data(using: .utf8),
              let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rows = root["technicalReviews"] as? [[String: Any]], rows.count <= 6 else {
            throw CullingAutoAnalysisError.invalidModelOutput("联合评审缺少技术复核结果。")
        }
        let matches = rows.filter { $0["id"] as? String == alias }
        guard matches.count == 1, let result = matches[0]["result"] as? [String: Any] else {
            throw CullingAutoAnalysisError.invalidModelOutput("联合技术复核缺失或重复。")
        }
        return try parseDetailReview(String(decoding: JSONSerialization.data(withJSONObject: result), as: UTF8.self),
            asset: asset, previous: previous, evidence: evidence, modelID: modelID)
    }
}

/// A source-verified score is committed under the same generation as the model
/// response. A newer independent score wins over a late joint assessment.
public struct CullingComparisonSuggestionCommit: Codable, Sendable {
    public var assetID: String
    public var suggestion: CullingSuggestion
    public var writeContext: CullingAnalysisWriteContext
    public init(assetID: String, suggestion: CullingSuggestion, writeContext: CullingAnalysisWriteContext) {
        self.assetID = assetID; self.suggestion = suggestion; self.writeContext = writeContext
    }
}
