import CryptoKit
import Foundation

public enum CullingSelectionOverride: String, Codable, CaseIterable, Sendable {
    case inherit, include, exclude
}

public enum CullingSelectionSource: String, Codable, Sendable {
    case explicitManual, manualRating, automaticRating, comparison
}

public enum CullingSelectionDecisionOrigin: String, Codable, Sendable {
    case direct, acceptedSuggestion, onlyThis, noneInScope, restoredAutomatic, undo
}

public struct CullingSelectionRecord: Codable, Equatable, Sendable {
    public var assetID: String
    public var sourceFingerprint: String
    public var override: CullingSelectionOverride
    public var manualRevision: Int64
    public var origin: CullingSelectionDecisionOrigin
    public var operationID: String
    public var updatedAt: Date

    public init(assetID: String, sourceFingerprint: String, override: CullingSelectionOverride = .inherit,
                manualRevision: Int64 = 0, origin: CullingSelectionDecisionOrigin = .direct,
                operationID: String = "", updatedAt: Date = Date()) {
        self.assetID = assetID; self.sourceFingerprint = sourceFingerprint; self.override = override
        self.manualRevision = manualRevision; self.origin = origin; self.operationID = operationID; self.updatedAt = updatedAt
    }
}

public struct CullingSelectionTarget: Codable, Equatable, Sendable {
    public var assetID: String
    public var sourceFingerprint: String
    public var expectedManualRevision: Int64
    public var verifiedSourceFingerprint: String?
    public init(assetID: String, sourceFingerprint: String, expectedManualRevision: Int64,
                verifiedSourceFingerprint: String? = nil) {
        self.assetID = assetID; self.sourceFingerprint = sourceFingerprint
        self.expectedManualRevision = expectedManualRevision; self.verifiedSourceFingerprint = verifiedSourceFingerprint
    }
}

public struct CullingSelectionDecision: Codable, Equatable, Sendable {
    public var target: CullingSelectionTarget
    public var override: CullingSelectionOverride
    public var origin: CullingSelectionDecisionOrigin
    public init(target: CullingSelectionTarget, override: CullingSelectionOverride,
                origin: CullingSelectionDecisionOrigin = .direct) {
        self.target = target; self.override = override; self.origin = origin
    }
}

public struct CullingReplacementEdge: Codable, Equatable, Sendable {
    public var keeperID: String
    public var alternativeID: String
    public var sourceFingerprints: [String: String]
    public var evidenceRevision: String
    public var requestIDs: [String]
    public var reason: String
    public var scopeID: String?
    public var constraintRevision: Int64?
    public var isEquivalent: Bool
    public init(keeperID: String, alternativeID: String, sourceFingerprints: [String: String],
                evidenceRevision: String, requestIDs: [String], reason: String,
                scopeID: String? = nil, constraintRevision: Int64? = nil, isEquivalent: Bool = false) {
        self.keeperID = keeperID; self.alternativeID = alternativeID; self.sourceFingerprints = sourceFingerprints
        self.evidenceRevision = evidenceRevision; self.requestIDs = requestIDs; self.reason = reason
        self.scopeID = scopeID; self.constraintRevision = constraintRevision; self.isEquivalent = isEquivalent
    }
}

public struct CullingSelectionEvaluation: Codable, Equatable, Sendable {
    public var selectedIDs: [String]
    public var replacementByID: [String: String]
    public var origins: [String: CullingSelectionSource]
    public var conflictIDs: [String]
    public var comparisonConflictIDs: [String]?
    public var staleManualIDs: [String]
    public var revision: String
    public static let policyVersion = "batch-selection-v1"
    public var selectedSet: Set<String> { Set(selectedIDs) }
    public init(selectedIDs: [String] = [], replacementByID: [String: String] = [:],
                origins: [String: CullingSelectionSource] = [:], conflictIDs: [String] = [],
                staleManualIDs: [String] = [], revision: String = "", comparisonConflictIDs: [String]? = nil) {
        self.selectedIDs = selectedIDs; self.replacementByID = replacementByID; self.origins = origins
        self.conflictIDs = conflictIDs; self.comparisonConflictIDs = comparisonConflictIDs
        self.staleManualIDs = staleManualIDs; self.revision = revision
    }
}

/// Pure selection policy: an alternative always has a directly evidenced, retained keeper.
/// Image/model validity is checked by the comparison service; this layer also fails closed
/// on source changes, conflicting directions, insufficient requests and preference cycles.
public enum CullingSelectionPolicy {
    public static func evaluate(items: [CullingItem], records: [String: CullingSelectionRecord] = [:],
                                edges: [CullingReplacementEdge] = [], preferredIDs: [String] = [],
                                automaticAlternativesEnabled: Bool = false,
                                fixedPartitionByID: [String: String] = [:],
                                controlRevision: Int64 = 0,
                                comparisonConflictIDs: [String] = []) -> CullingSelectionEvaluation {
        let byID = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>()
        let ordered = items.map(\.id).filter { seen.insert($0).inserted }
        let positions = Dictionary(uniqueKeysWithValues: ordered.enumerated().map { ($0.element, $0.offset) })
        var baseline = Set<String>(), protected = Set<String>(), origins: [String: CullingSelectionSource] = [:]
        var stale = [String](), conflicts = [String]()
        for id in ordered {
            guard let item = byID[id] else { continue }
            let stored = records[id]
            let record = stored?.sourceFingerprint == item.asset.fingerprint ? stored : nil
            if let stored, stored.sourceFingerprint != item.asset.fingerprint, stored.override != .inherit { stale.append(id) }
            if record?.override == .exclude { continue }
            if record?.override == .include {
                baseline.insert(id); protected.insert(id); origins[id] = .explicitManual
                if item.currentGrade == -1 { conflicts.append(id) }
                continue
            }
            guard let grade = item.currentGrade, grade >= 4 else { continue }
            baseline.insert(id)
            if item.hasManualGrade { protected.insert(id); origins[id] = .manualRating }
            else { origins[id] = .automaticRating }
        }
        var directed = Set<SelectionPair>()
        if automaticAlternativesEnabled {
            for edge in edges {
                guard edge.keeperID != edge.alternativeID, baseline.contains(edge.keeperID), baseline.contains(edge.alternativeID),
                      !edge.evidenceRevision.isEmpty, Set(edge.requestIDs).count >= 2,
                      edge.requestIDs.allSatisfy({ !$0.isEmpty }),
                      let a = byID[edge.keeperID], let b = byID[edge.alternativeID],
                      edge.sourceFingerprints[a.id] == a.asset.fingerprint,
                      edge.sourceFingerprints[b.id] == b.asset.fingerprint else { continue }
                let pa = fixedPartitionByID[a.id], pb = fixedPartitionByID[b.id]
                if (pa != nil || pb != nil), pa != pb { continue }
                let pair: SelectionPair
                if edge.isEquivalent, (positions[a.id] ?? .max) > (positions[b.id] ?? .max) {
                    pair = SelectionPair(a: b.id, b: a.id)
                } else { pair = SelectionPair(a: a.id, b: b.id) }
                directed.insert(pair)
            }
        }
        let cyclic = cyclicPairs(directed)
        let comparisonConflicts = Set(comparisonConflictIDs).union(cyclic.flatMap { [$0.a, $0.b] })
        let orderedComparisonConflicts = ordered.filter { comparisonConflicts.contains($0) }
        let valid = directed.subtracting(cyclic)
        var incoming: [String: Set<String>] = [:]
        for pair in valid { incoming[pair.b, default: []].insert(pair.a) }
        let preferred = Set(preferredIDs)
        let candidates = ordered.filter { baseline.contains($0) && !protected.contains($0) }.sorted {
            if preferred.contains($0) != preferred.contains($1) { return preferred.contains($0) }
            return (positions[$0] ?? .max) < (positions[$1] ?? .max)
        }
        var selected = protected, replacements: [String: String] = [:]
        for id in candidates {
            let roots = (incoming[id] ?? []).intersection(selected).sorted { (positions[$0] ?? .max) < (positions[$1] ?? .max) }
            if let root = roots.first {
                replacements[id] = root
                if origins[root] == .automaticRating { origins[root] = .comparison }
            } else { selected.insert(id) }
        }
        let selectedIDs = ordered.filter { selected.contains($0) }
        origins = origins.filter { selected.contains($0.key) }
        struct RevisionInput: Encodable {
            let version: String
            let items: [[String]]
            let records: [CullingSelectionRecord]
            let selected: [String]
            let replacements: [String: String]
            let origins: [String: CullingSelectionSource]
            let controlRevision: Int64
            let comparisonConflictIDs: [String]
        }
        let revisionInput = RevisionInput(version: CullingSelectionEvaluation.policyVersion,
            items: ordered.compactMap { id in byID[id].map { [id, $0.asset.fingerprint, String($0.annotation.revision), $0.currentSuggestionRevision ?? ""] } },
            records: records.values.sorted { $0.assetID < $1.assetID }, selected: selectedIDs,
            replacements: replacements, origins: origins, controlRevision: controlRevision,
            comparisonConflictIDs: orderedComparisonConflicts)
        return CullingSelectionEvaluation(selectedIDs: selectedIDs, replacementByID: replacements, origins: origins,
                                          conflictIDs: conflicts, staleManualIDs: stale, revision: selectionDigest(revisionInput),
                                          comparisonConflictIDs: orderedComparisonConflicts)
    }

    private struct SelectionPair: Hashable { let a: String; let b: String }
    private static func cyclicPairs(_ edges: Set<SelectionPair>) -> Set<SelectionPair> {
        var graph: [String: [String]] = [:]
        for edge in edges { graph[edge.a, default: []].append(edge.b) }
        var index = 0, indices: [String: Int] = [:], low: [String: Int] = [:], stack: [String] = [], onStack = Set<String>()
        var components: [String: Int] = [:], component = 0
        func visit(_ node: String) {
            indices[node] = index; low[node] = index; index += 1; stack.append(node); onStack.insert(node)
            for next in graph[node] ?? [] {
                if indices[next] == nil { visit(next); low[node] = min(low[node]!, low[next]!) }
                else if onStack.contains(next) { low[node] = min(low[node]!, indices[next]!) }
            }
            if low[node] == indices[node] {
                while let last = stack.popLast() {
                    onStack.remove(last); components[last] = component
                    if last == node { break }
                }
                component += 1
            }
        }
        for node in Set(edges.flatMap { [$0.a, $0.b] }).sorted() where indices[node] == nil { visit(node) }
        return Set(edges.filter { components[$0.a] == components[$0.b] })
    }
}

func selectionDigest<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
    guard let data = try? encoder.encode(value) else { return "invalid-selection-input" }
    return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

public struct CullingSelectionPatch: Codable, Equatable, Sendable {
    public var before: CullingSelectionRecord?
    public var after: CullingSelectionRecord
}
public struct CullingSelectionReceipt: Codable, Equatable, Sendable {
    public var id: String
    public var batchID: String
    public var patches: [CullingSelectionPatch]
    public var requestDigest: String
}

public struct CullingComparisonControl: Codable, Equatable, Sendable {
    public var revision: Int64 = 0
    public var constraintRevision: Int64 = 0
    public var automaticSuggestionsEnabled = true
    public var automaticAlternativesEnabled = false
    public var budgetEpoch = UUID().uuidString
    public var requestLimit = 120
    public var usedRequests = 0
    public var activeSeconds: Double = 0
    public var timeLimitSeconds: Double = 1_800
    public var deferredScopeRevisions: [String: String] = [:]
    public init() {}
}

public struct CullingSelectionState: Codable, Equatable, Sendable {
    public var records: [String: CullingSelectionRecord]
    public var evaluation: CullingSelectionEvaluation
    public var control: CullingComparisonControl
}

public enum CullingStoredComparisonStatus: String, Codable, Sendable {
    case queued, running, paused, completed, partial, failed, stale, cancelled
    var reservesBudget: Bool { self == .queued || self == .running }
}

public enum CullingComparisonBudgetSource: String, Codable, Sendable { case batch, explicit }

public struct CullingStoredComparisonRun: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var batchID: String
    public var scopeID: String
    public var sourceFingerprints: [String: String]
    public var analysisEpochs: [String: Int64]
    public var inputRevision: String
    public var constraintRevision: Int64
    public var generation: Int64
    public var status: CullingStoredComparisonStatus
    public var reason: String?
    public var payload: Data
    public var requestLimit: Int
    public var usedRequests: Int
    public var foreground: Bool
    public var budgetSource: CullingComparisonBudgetSource? = nil
    public var budgetEpoch: String
    public var pendingRequestID: String?
    public var activeSeconds: Double
    public var timeLimitSeconds: Double
    public var edges: [CullingReplacementEdge]
    public var preferredIDs: [String]
    public var createdAt: Date
    public var updatedAt: Date
    public var usesBatchBudget: Bool { budgetSource.map { $0 == .batch } ?? !foreground }
}

public struct CullingAnalysisWriteContext: Codable, Equatable, Sendable {
    public var analysisEpoch: Int64
    public var suggestionRevision: String?
}

public enum CullingSelectionError: Error, LocalizedError, Sendable {
    case staleSelection(String), staleEvaluation, staleConstraints, staleRun, budgetExhausted, budgetReserved
    case invalidOperation(String), invalidEvidence(String)
    public var errorDescription: String? {
        switch self {
        case let .staleSelection(id): "素材的本次选用已改变，请刷新后再操作：\(id)"
        case .staleEvaluation: "选用建议已经更新，请核对新清单后重试。"
        case .staleConstraints: "分组范围已经改变，请核对后重试。"
        case .staleRun: "这次比较已经暂停、失效或被替换，旧结果未写入。"
        case .budgetExhausted: "本轮比较预算已用完，已有结果保留；可明确继续比较。"
        case .budgetReserved: "正在等待其他比较释放预留额度。"
        case let .invalidOperation(reason): "选用操作无效：\(reason)"
        case let .invalidEvidence(reason): "比较证据无效：\(reason)"
        }
    }
}
