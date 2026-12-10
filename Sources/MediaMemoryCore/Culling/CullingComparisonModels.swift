import CryptoKit
import Foundation

public struct CullingComparisonInput: Sendable {
    public var asset: MediaAssetRecord
    public var url: URL
    public init(asset: MediaAssetRecord, url: URL) { self.asset = asset; self.url = url }
}

public enum CullingComparisonStatus: String, Codable, Sendable {
    case queued, running, paused, completed, partial, failed, stale, cancelled
    public var isTerminal: Bool { [.completed, .partial, .failed, .stale, .cancelled].contains(self) }
}

public enum CullingComparisonTaskMode: String, Codable, Sendable { case nominate, decide, challenge }
public enum CullingComparisonAssessmentStatus: String, Codable, Sendable { case observed, unresolved }
public enum CullingComparisonReasonCode: String, Codable, Sendable {
    case none, insufficient_pixels, subject_unmatched, material_defect
}
public enum CullingComparisonVerdict: String, Codable, Sendable { case preferred, equivalent, undetermined, different_value }
public enum CullingComparisonSubstitutability: String, Codable, Sendable { case yes, no, unknown }
public enum CullingComparisonCriterion: String, Codable, Sendable { case subject, technical, moment, composition, lightColor }
public enum CullingComparisonStrength: String, Codable, Sendable { case minor, material }

public struct CullingComparisonAssessment: Codable, Equatable, Sendable {
    public var id: String
    public var status: CullingComparisonAssessmentStatus
    public var reasonCode: CullingComparisonReasonCode
    public init(id: String, status: CullingComparisonAssessmentStatus = .observed,
                reasonCode: CullingComparisonReasonCode = .none) {
        self.id = id; self.status = status; self.reasonCode = reasonCode
    }
}

public struct CullingComparisonEvidenceReference: Codable, Equatable, Sendable {
    public var id: String
    public var imageIndex: Int
    public var region: [Double]
    public init(id: String, imageIndex: Int, region: [Double]) {
        self.id = id; self.imageIndex = imageIndex; self.region = region
    }
}

public struct CullingComparisonDetailTarget: Codable, Equatable, Sendable {
    public var id: String
    public var subject: String
    public var region: [Double]
    public init(id: String, subject: String, region: [Double]) {
        self.id = id; self.subject = subject; self.region = region
    }
}

public struct CullingComparisonRelation: Codable, Equatable, Sendable {
    public var a: String
    public var b: String
    public var verdict: CullingComparisonVerdict
    public var preferredID: String?
    public var substitutable: CullingComparisonSubstitutability
    public var criterion: CullingComparisonCriterion
    public var strength: CullingComparisonStrength
    public var evidenceRefs: [CullingComparisonEvidenceReference]
    public var needsDetail: [CullingComparisonDetailTarget]
    public var reason: String
    public init(a: String, b: String, verdict: CullingComparisonVerdict, preferredID: String? = nil,
                substitutable: CullingComparisonSubstitutability = .unknown,
                criterion: CullingComparisonCriterion = .moment, strength: CullingComparisonStrength = .material,
                evidenceRefs: [CullingComparisonEvidenceReference] = [],
                needsDetail: [CullingComparisonDetailTarget] = [], reason: String) {
        self.a = a; self.b = b; self.verdict = verdict; self.preferredID = preferredID
        self.substitutable = substitutable; self.criterion = criterion; self.strength = strength
        self.evidenceRefs = evidenceRefs; self.needsDetail = needsDetail; self.reason = reason
    }
    public var pairKey: String { CullingComparisonDigest.of([a, b].sorted()) }
    public var isDecisive: Bool { (verdict == .preferred || verdict == .equivalent) && needsDetail.isEmpty }
}

public struct CullingComparisonResponse: Codable, Equatable, Sendable {
    public var schemaVersion: Int
    public var inputIDs: [String]
    public var assessments: [CullingComparisonAssessment]
    public var primaryCandidates: [String]
    public var distinctMomentIDs: [String]
    public var relations: [CullingComparisonRelation]
    public init(schemaVersion: Int = 1, inputIDs: [String], assessments: [CullingComparisonAssessment],
                primaryCandidates: [String], distinctMomentIDs: [String] = [], relations: [CullingComparisonRelation] = []) {
        self.schemaVersion = schemaVersion; self.inputIDs = inputIDs; self.assessments = assessments
        self.primaryCandidates = primaryCandidates; self.distinctMomentIDs = distinctMomentIDs; self.relations = relations
    }
}

/// Describes bytes that were actually supplied, without retaining images in the journal.
public struct CullingComparisonImageStamp: Codable, Equatable, Sendable {
    public var assetID: String
    public var renderingRevision: String
    public var pixelDigest: String
    public var region: [Double]
    public var sourcePixelDetail: Bool
    public init(assetID: String, renderingRevision: String, pixelDigest: String,
                region: [Double] = [0, 0, 1, 1], sourcePixelDetail: Bool = false) {
        self.assetID = assetID; self.renderingRevision = renderingRevision; self.pixelDigest = pixelDigest
        self.region = region; self.sourcePixelDetail = sourcePixelDetail
    }
}

public struct CullingComparisonRequest: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var memberIDs: [String]
    public var aliases: [String: String]
    public var mode: CullingComparisonTaskMode
    public var anchorID: String?
    public var images: [CullingComparisonImageStamp]
    public var contextRevision: String
    /// Includes the unordered candidate set, each image package, model/configuration and purpose.
    public var evidenceRevision: String
    /// Ordered request identity, deliberately different after a permutation.
    public var requestKey: String
    public var pairedRequestID: String?
    /// Optional absolute assessments share the supplied overviews. They do not
    /// change the evidence used to validate the relative comparison's second vote.
    public var scoringIDs: [String]?
    public var technicalReviewRevisions: [String: String]?
    public var createdAt: Date
    public init(id: String = UUID().uuidString, memberIDs: [String], aliases: [String: String],
                mode: CullingComparisonTaskMode, anchorID: String? = nil,
                images: [CullingComparisonImageStamp], contextRevision: String,
                pairedRequestID: String? = nil, scoringIDs: [String] = [], technicalReviewRevisions: [String: String] = [:], createdAt: Date = Date()) {
        self.id = id; self.memberIDs = memberIDs; self.aliases = aliases; self.mode = mode; self.anchorID = anchorID
        self.images = images; self.contextRevision = contextRevision
        self.pairedRequestID = pairedRequestID; self.createdAt = createdAt
        self.scoringIDs = scoringIDs.isEmpty ? nil : scoringIDs
        self.technicalReviewRevisions = technicalReviewRevisions.isEmpty ? nil : technicalReviewRevisions
        let sortedImages = images.sorted { left, right in
            if left.assetID != right.assetID { return left.assetID < right.assetID }
            return left.pixelDigest < right.pixelDigest
        }
        self.evidenceRevision = CullingComparisonDigest.of([contextRevision, mode.rawValue, anchorID ?? "",
            CullingComparisonDigest.of(memberIDs.sorted()), CullingComparisonDigest.of(sortedImages)])
        self.requestKey = CullingComparisonDigest.of([self.evidenceRevision,
            CullingComparisonDigest.of(memberIDs), CullingComparisonDigest.of(images),
            CullingComparisonDigest.of(scoringIDs), CullingComparisonDigest.of(technicalReviewRevisions)])
    }
}

public struct CullingComparisonRecord: Codable, Equatable, Sendable {
    public var request: CullingComparisonRequest
    public var response: CullingComparisonResponse
    public init(request: CullingComparisonRequest, response: CullingComparisonResponse) {
        self.request = request; self.response = response
    }
}

public enum CullingComparisonError: Error, LocalizedError, Sendable {
    case invalidScope, invalidResponse(String), staleRequest, unavailableEvidence(String), budgetExhausted
    public var errorDescription: String? {
        switch self {
        case .invalidScope: "请选择 2–60 张不同的照片进行比较。"
        case let .invalidResponse(reason): "比较结果无法使用：\(reason)"
        case .staleRequest: "比较范围或运行版本已改变，旧结果未被采用。"
        case let .unavailableEvidence(reason): "未能核实比较证据：\(reason)"
        case .budgetExhausted: "本次比较预算已用完，已有候选已保存。"
        }
    }
}

public enum CullingComparisonDigest {
    public static func of<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(value) else { return "invalid" }
        return dataDigest(data)
    }
    public static func dataDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// The whole response is validated before any relation can influence selection.
public enum CullingComparisonProtocol {
    public static func parse(_ data: Data, request: CullingComparisonRequest) throws -> CullingComparisonResponse {
        guard data.count <= 65_536 else {
            throw CullingComparisonError.invalidResponse("JSON 超过大小限制")
        }
        var body = data
        // Some local models wrap an otherwise valid JSON response in a single
        // Markdown fence. Remove only that envelope; all field/evidence checks
        // below remain mandatory, and surrounding prose is still rejected.
        if let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           text.hasPrefix("```"), let newline = text.firstIndex(of: "\n"), text.hasSuffix("```") {
            let opener = text[..<newline].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if opener == "```json" || opener == "```" {
                body = Data(text[text.index(after: newline)..<text.index(text.endIndex, offsetBy: -3)].utf8)
            }
        }
        guard let raw = try? JSONDecoder().decode(CullingComparisonResponse.self, from: body) else {
            throw CullingComparisonError.invalidResponse("JSON 缺失、截断或超过大小限制")
        }
        guard Set(request.aliases.values).count == request.aliases.count,
              request.memberIDs.allSatisfy({ request.aliases[$0] != nil }) else {
            throw CullingComparisonError.invalidResponse("请求别名映射无效")
        }
        let inverse = Dictionary(uniqueKeysWithValues: request.aliases.map { ($0.value, $0.key) })
        func real(_ alias: String) throws -> String {
            guard let id = inverse[alias] else { throw CullingComparisonError.invalidResponse("包含未知素材 ID") }
            return id
        }
        var response = raw
        response.inputIDs = try raw.inputIDs.map(real)
        response.assessments = try raw.assessments.map {
            .init(id: try real($0.id), status: $0.status, reasonCode: $0.reasonCode)
        }
        response.primaryCandidates = try raw.primaryCandidates.map(real)
        response.distinctMomentIDs = try raw.distinctMomentIDs.map(real)
        response.relations = try raw.relations.map { relation in
            var result = relation
            result.a = try real(relation.a); result.b = try real(relation.b)
            result.preferredID = try relation.preferredID.map(real)
            result.evidenceRefs = try relation.evidenceRefs.map {
                .init(id: try real($0.id), imageIndex: $0.imageIndex, region: $0.region)
            }
            result.needsDetail = try relation.needsDetail.map {
                .init(id: try real($0.id), subject: $0.subject, region: $0.region)
            }
            return result
        }
        try validate(response, request: request)
        return response
    }

    public static func validate(_ response: CullingComparisonResponse, request: CullingComparisonRequest) throws {
        func require(_ condition: Bool, _ message: String) throws {
            if !condition { throw CullingComparisonError.invalidResponse(message) }
        }
        let ids = Set(request.memberIDs)
        try require((2...6).contains(ids.count) && ids.count == request.memberIDs.count, "输入范围无效")
        try require(response.schemaVersion == 1, "不支持的结果版本")
        try require(response.inputIDs.count == ids.count && Set(response.inputIDs) == ids, "输入 ID 缺失或重复")
        try require(response.assessments.count == ids.count && Set(response.assessments.map(\.id)) == ids, "逐项评价不完整")
        let observed = Set(response.assessments.filter { $0.status == .observed }.map(\.id))
        for values in [response.primaryCandidates, response.distinctMomentIDs] {
            try require(Set(values).count == values.count && Set(values).isSubset(of: observed), "候选引用未决或重复素材")
        }
        try require(request.mode != .nominate || response.primaryCandidates.count <= 2, "提名超过两项")
        try require(response.relations.count <= 6, "比较关系超过上限")
        var pairs = Set<String>()
        for relation in response.relations {
            try require(relation.a != relation.b && ids.contains(relation.a) && ids.contains(relation.b), "关系素材无效")
            try require(pairs.insert(relation.pairKey).inserted, "重复的照片关系")
            try require(!relation.reason.isEmpty && relation.reason.count <= 40 && !relation.reason.contains("\0"), "比较理由无效")
            if relation.verdict == .preferred {
                try require(relation.preferredID == relation.a || relation.preferredID == relation.b, "偏好方缺失")
            } else { try require(relation.preferredID == nil, "非偏好关系不能指定赢家") }
            if [.undetermined, .different_value].contains(relation.verdict) {
                try require(relation.substitutable != .yes, "未决或独立价值不能可替代")
            }
            try require(relation.evidenceRefs.count <= 6 && relation.needsDetail.count <= 4, "证据引用超出上限")
            for reference in relation.evidenceRefs {
                try require([relation.a, relation.b].contains(reference.id) && request.images.indices.contains(reference.imageIndex), "证据引用无效")
                let image = request.images[reference.imageIndex]
                try require(image.assetID == reference.id && region(reference.region, inside: image.region), "证据不属于对应素材或裁片")
            }
            for target in relation.needsDetail {
                try require([relation.a, relation.b].contains(target.id) && !target.subject.isEmpty && target.subject.count <= 40
                    && region(target.region), "细节区域无效")
            }
            if relation.isDecisive {
                try require(observed.contains(relation.a) && observed.contains(relation.b)
                    && Set(relation.evidenceRefs.map(\.id)) == Set([relation.a, relation.b]), "明确关系缺少双方证据")
            }
        }
        if request.mode == .challenge {
            guard let anchor = request.anchorID, ids.contains(anchor) else { throw CullingComparisonError.invalidResponse("缺少比较基准") }
            for id in ids where id != anchor {
                try require(response.relations.contains { Set([$0.a, $0.b]) == Set([anchor, id]) }, "未逐一比较基准与成员")
            }
        }
    }

    public static func region(_ values: [Double], inside bounds: [Double] = [0, 0, 1, 1]) -> Bool {
        guard values.count == 4, bounds.count == 4, values.allSatisfy(\.isFinite), bounds.allSatisfy(\.isFinite),
              values[2] > 0, values[3] > 0, bounds[2] > 0, bounds[3] > 0 else { return false }
        let epsilon = 0.000001
        return values[0] >= bounds[0] - epsilon && values[1] >= bounds[1] - epsilon
            && values[0] + values[2] <= bounds[0] + bounds[2] + epsilon
            && values[1] + values[3] <= bounds[1] + bounds[3] + epsilon
    }
}
