import Foundation

public struct CullingExportSelectionContext: Codable, Equatable, Sendable {
    public var source: String
    public var manualRevision: Int64
    public var manualDecisionOrigin: String?
    public var groupRevision: String?
    public var scopeRevision: String?
    public var comparisonSummary: String?
    public var evidenceIDs: [String]
    /// References, never paths to files that were not copied.
    public var alternativeIDs: [String]
    public var unresolved: Bool

    public init(source: String, manualRevision: Int64 = 0, manualDecisionOrigin: String? = nil,
                groupRevision: String? = nil, scopeRevision: String? = nil,
                comparisonSummary: String? = nil, evidenceIDs: [String] = [],
                alternativeIDs: [String] = [], unresolved: Bool = false) {
        self.source = source; self.manualRevision = manualRevision
        self.manualDecisionOrigin = manualDecisionOrigin; self.groupRevision = groupRevision
        self.scopeRevision = scopeRevision; self.comparisonSummary = comparisonSummary
        self.evidenceIDs = evidenceIDs; self.alternativeIDs = alternativeIDs; self.unresolved = unresolved
    }
}

public struct CullingExportSnapshotMetadata: Codable, Equatable, Sendable {
    public let snapshotID: String
    public let batchID: String
    public let frozenAt: Date
    public let selectionPolicyVersion: String
    public let evaluationRevision: String
    public let mode: String

    public init(batchID: String, evaluationRevision: String, mode: String,
                snapshotID: String = UUID().uuidString, frozenAt: Date = Date()) {
        self.snapshotID = snapshotID; self.batchID = batchID; self.frozenAt = frozenAt
        self.selectionPolicyVersion = CullingSelectionEvaluation.policyVersion
        self.evaluationRevision = evaluationRevision; self.mode = mode
    }
}

/// Value snapshot: copying and the manifest consume exactly the same item versions.
public struct CullingExportSnapshot: Equatable, Sendable, Identifiable {
    public var id: String { metadata.snapshotID }
    public let metadata: CullingExportSnapshotMetadata
    public let batchName: String
    public let items: [CullingItem]
    public let contexts: [String: CullingExportSelectionContext]
    public let manualRevisions: [String: Int64]
    public let constraintRevision: String
    private let annotationRevisions: [String: Int64]

    public init(batchID: String, batchName: String, items: [CullingItem], allItems: [CullingItem],
                contexts: [String: CullingExportSelectionContext], manualRevisions: [String: Int64],
                constraintRevision: String, evaluationRevision: String, mode: String) {
        metadata = CullingExportSnapshotMetadata(batchID: batchID, evaluationRevision: evaluationRevision, mode: mode)
        self.batchName = batchName; self.items = items; self.contexts = contexts
        self.manualRevisions = manualRevisions; self.constraintRevision = constraintRevision
        annotationRevisions = Dictionary(uniqueKeysWithValues: allItems.map { ($0.id, $0.annotation.revision) })
    }

    /// AI changes are intentionally excluded. Human changes require the panel to refresh.
    public func hasHumanOrSourceChanges(items current: [CullingItem], manualRevisions: [String: Int64],
                                        constraintRevision: String) -> Bool {
        guard self.manualRevisions == manualRevisions, self.constraintRevision == constraintRevision else { return true }
        let byID = Dictionary(uniqueKeysWithValues: current.map { ($0.id, $0) })
        if items.contains(where: { byID[$0.id]?.asset.fingerprint != $0.asset.fingerprint }) { return true }
        return annotationRevisions.contains { id, revision in byID[id]?.annotation.revision != revision }
    }
}
